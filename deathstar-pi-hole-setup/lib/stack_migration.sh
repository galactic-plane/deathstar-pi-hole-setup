#!/bin/bash
#===============================================================================
# File: stack_migration.sh
# Project: Death Star Pi-hole Setup
# Description: Brings the base docker-compose.yml files forward when they
#              match a KNOWN-OLD pattern, and leaves everything else alone.
#
#              The base files are not ours: internet-pi rewrites
#              ~/internet-monitoring/docker-compose.yml on every playbook run,
#              and a Pi like the live one defines all of its services there by
#              hand. The override renderer (security_stack.sh) only ever ADDS
#              services the base file lacks. Moving a service that a base file
#              already defines is done here, and only for these patterns:
#
#                image      a floating tag (":latest", or none) of a service in
#                           stack_versions.sh -> its pinned tag; the retired
#                           Unbound image (see below)
#                ping,      a published exporter port on every interface ->
#                speedtest  "expose" only (Prometheus uses the Docker network)
#                nodeexp,   9100 / 9617 published on every interface ->
#                pihole-    127.0.0.1, in the forms port_form recognises (bare,
#                exporter   "0.0.0.0:...", "/tcp", a trailing comment, which is
#                           kept); any other entry is reported, not edited
#                nodeexp    also: privileged: true dropped; "/:/rootfs:ro" ->
#                           ":ro,rslave"; the deprecated ignored-mount-points
#                           flag -> mount-points-exclude (plus --path.rootfs)
#                prometheus the --web.console.* flags, which point at console
#                           files Prometheus 3 no longer ships. When they sit in
#                           a form that cannot be edited (a scalar command) the
#                           service is HELD: its image is neither moved nor
#                           pulled until they are taken out by hand
#                every      no log limits -> "logging: *logging" (json-file,
#                service    10m x 3) and the x-logging anchor it points at.
#                of ours    "Of ours" is the services in stack_versions.sh plus
#                           ntopng; a service this repo does not manage is
#                           never edited (the Docker daemon default in
#                           daemon.json caps its logs whenever it is recreated)
#                unbound    mvance/unbound-rpi, when the block is exactly the
#                           old template's shape -> the template's klutchell
#                           block (only with --unbound: it needs the swap
#                           sequence in security_stack.sh around it). A
#                           klutchell block on a floating tag is repinned, and
#                           replaced the same way when its definition has a
#                           fault the distroless image cannot live with: a
#                           shell healthcheck, "@127.0.0.1" before "-p 5335",
#                           5335 published, custom.conf.d not mounted. A block
#                           of any other shape is never repinned, so the swap
#                           is refused before anything stops; a pinned
#                           klutchell with such a fault is reported, not edited
#
#              Rules that keep it safe:
#                * Known patterns only. Anything else - a custom tag, a changed
#                  port list, an extra node-exporter flag, other log options, a
#                  layout the parser does not understand - is reported and
#                  left alone. Nothing is guessed.
#                * Unbound is not edited at all outside its swap, not even for
#                  log limits: any edit makes Compose recreate the resolver,
#                  and a recreate belongs inside the checked sequence (pull,
#                  checkconf, health, restart Pi-hole, verify DNS). A current
#                  Unbound that lacks log limits is reported, not edited.
#                * Volumes are never renamed or removed (a renamed volume is an
#                  empty one): ntfy_data stays ntfy_data, an unused unbound_data
#                  stays declared.
#                * The ports of Prometheus (9090), Grafana (3030) and Pi-hole
#                  (53/80/443) are never edited: they stay reachable from the
#                  LAN and tailnet.
#                * ntopng is built locally and never pulled (stack_versions.sh
#                  names it, not its build: section), so its image is never
#                  judged or repinned; it is "of ours", so the log-limit rule
#                  does edit its block when the limits are missing. The
#                  speedtest exporter's known local build
#                  (deathstar/speedtest-exporter:*, DS_LOCAL_SERVICE_IMAGES)
#                  is current the same way and is never repinned to the
#                  pinned upstream image, which a fresh install still gets.
#                * Backup first, validate with `docker compose config -q`,
#                  restore on rejection: _dsh_compose_commit in
#                  stack_hardening.sh, the same path as every other rewrite.
#                * Idempotent: a migrated file is a known-current file, so a
#                  second run changes nothing.
#
#              The parser reads compose files with the layout internet-pi
#              writes (services at 2 spaces, keys at 4). Log options are read
#              in block style and in flow style (`options: {max-size: "10m",
#              max-file: "3"}`, the form the live Pi's anchor is written in),
#              in the x-logging anchor and in a service's own logging block.
#              It is a line-based rewriter, not a YAML library: comments,
#              quoting and the order of keys in the user's file survive.
#
#              Should be sourced by other scripts. Prints nothing by itself.
#
# Target Environment:
#   OS: Raspberry Pi OS aarch64 (Debian 13 "trixie")
#   Host: Raspberry Pi 5 Model B Rev 1.1
#   Shell: bash
#   Dependencies: awk (mawk or gawk, POSIX features only), docker compose
#
# Author: galactic-plane
# Repository: https://github.com/galactic-plane/deathstar-pi-hole-setup
# License: See LICENSE file
#===============================================================================

# Pipelines in command substitutions are intentional and guarded
# shellcheck disable=SC2312
# DS_UNBOUND_IMAGE comes from stack_versions.sh, sourced below
# shellcheck disable=SC2154

if ! declare -F ds_image_state >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/stack_versions.sh"
fi
if ! declare -F _dsh_compose_commit >/dev/null 2>&1; then
    # stack_hardening.sh loads this file at its end; the flag, read there, stops
    # it doing so a second time while it is being loaded from here
    # shellcheck disable=SC2034
    DSM_LOADING="true"
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/stack_hardening.sh"
    unset DSM_LOADING
fi

# Where the compose template lives; security_stack.sh answers when it is loaded
DSM_DEFAULT_ASSETS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/stack/internet-monitoring"

# Counts of what the last ds_migrate_compose call changed / would change, and
# of the definitions it left alone because they are not a known pattern
DSM_CHANGES=0
DSM_LEFT_ALONE=0

# The report of the last call: "<kind><TAB><service><TAB><message>" lines.
# kinds: migrated, pending, custom, held, shim, layout
# (held: the service's image stays as it is, and must not be pulled either, because its definition
# cannot move to the newer image with it - see ds_migration_held_services)
DSM_REPORT=""

#===============================================================================
# The rewriter (awk)
#===============================================================================
# Two modes, one program:
#   -v mode=list   print "<service><TAB><image>" for every service
#   -v mode=run    write the migrated file to -v out=<file> (nothing is written
#                  when there is nothing to change) and print the report
# Inputs, all computed in bash so the version policy stays in stack_versions.sh:
#   imgstate      "<service>=current|old|custom ..."
#   repin         "<service>=<pinned image> ..." for the services whose image
#                 may be replaced in this call
#   managed       "<service>=1 ..." for every service this repo manages
#   do_unbound    1 when the Unbound block may be replaced
#   unbound_pin   the pinned Unbound image
#   unbound_src   file holding the template's Unbound block
_DSM_AWK=$(cat <<'AWK'
function say(kind, svc, msg) { printf "%s\t%s\t%s\n", kind, svc, msg }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function indent(line) { match(line, /^ */); return RLENGTH }
function pre_of(line) { match(line, /^ */); return substr(line, 1, RLENGTH) }
function blank(line) { return line ~ /^[ ]*(#.*)?$/ }
function starts(s, p) { return substr(s, 1, length(p)) == p }

# A scalar's text: one pair of quotes or a trailing comment removed
function scalar(s,   q, c) {
    s = trim(s)
    c = substr(s, 1, 1)
    if (c == "#") return ""
    if (c == "\"" || c == SQ) {
        q = index(substr(s, 2), c)
        if (q > 0) return substr(s, 2, q - 1)
        return s
    }
    sub(/[ \t]+#.*$/, "", s)
    return trim(s)
}

function split_pairs(str, arr,   n, a, i, k) {
    n = split(str, a, " ")
    for (i = 1; i <= n; i++) {
        k = index(a[i], "=")
        if (k > 1) arr[substr(a[i], 1, k - 1)] = substr(a[i], k + 1)
    }
}

# Edits are collected first and applied when the file is written. (Plain if
# statements: mawk creates the element on the left of "=" before it evaluates
# the right-hand side, so "(i in A) ? ... : ..." there is always true.)
function add_before(i, text) { if (i in BEF) BEF[i] = BEF[i] "\n" text; else BEF[i] = text; nedits++ }
function add_after(i, text)  { if (i in AFT) AFT[i] = AFT[i] "\n" text; else AFT[i] = text; nedits++ }
function del(i)              { if (!(i in DEL)) { DEL[i] = 1; nedits++ } }
function repl(i, text)       { REP[i] = text; nedits++ }
function del_range(a, b,   i) { for (i = a; i <= b; i++) del(i) }

# The image name without tag and digest
function repo_of(img) {
    sub(/@.*$/, "", img)
    match(img, /[^\/]*$/)
    if (index(substr(img, RSTART), ":") > 0) sub(/:[^:\/]*$/, "", img)
    return img
}

# The key of a line that is exactly a 4-space "key:" line, else ""
function keyline(line,   t, k, name, rest) {
    if (substr(line, 1, 4) != "    " || substr(line, 5, 1) == " ") return ""
    t = substr(line, 5)
    k = index(t, ":")
    if (k < 2) return ""
    name = substr(t, 1, k - 1)
    rest = substr(t, k + 1)
    if (name !~ /^[A-Za-z0-9_.<-]+$/) return ""
    if (rest != "" && substr(rest, 1, 1) != " ") return ""
    return name
}

function layout(msg) { say("layout", "-", msg " - left alone"); bad_layout = 1 }

# Services, from the "services:" block
function discover(   i, line, ind, name, e, s, svc_end) {
    svc_line = 0
    for (i = 1; i <= nl; i++) {
        if (L[i] ~ /^services:[ ]*(#.*)?$/) { svc_line = i; break }
    }
    if (!svc_line) { layout("no block-style services: section"); return 0 }
    svc_end = nl
    for (i = svc_line + 1; i <= nl; i++) {
        # a line that starts with a tab is not a new top-level key; the tab check below names it
        if (L[i] ~ /^[^ \t#]/) { svc_end = i - 1; break }
    }
    ns = 0
    for (i = svc_line + 1; i <= svc_end; i++) {
        line = L[i]
        if (blank(line)) continue
        if (index(line, "\t") > 0) { layout("tab characters in the services block"); return 0 }
        ind = indent(line)
        if (ind == 2) {
            if (line !~ /^  [A-Za-z0-9_.-]+:[ ]*(#.*)?$/) { layout("a service is not in plain block form: " trim(line)); return 0 }
            name = line
            sub(/^  /, "", name)
            sub(/:.*$/, "", name)
            ns++
            SN[ns] = name; SH[ns] = i; SIDX[name] = ns
        } else if (ns == 0 || ind < 4) {
            layout("services are not indented the way internet-pi writes them")
            return 0
        } else if (ind == 4 && keyline(line) == "" && line !~ /^    -[ ]/) {
            layout("a service key is not in plain block form: " trim(line))
            return 0
        }
        if (keyline(line) == "<<") { layout("merge keys (<<:) are in use"); return 0 }
    }
    for (s = 1; s <= ns; s++) {
        e = (s < ns) ? SH[s + 1] - 1 : svc_end
        # blank lines and comments at service level belong to what follows
        while (e > SH[s] && (L[e] ~ /^[ ]*$/ || L[e] ~ /^(  | )?#/)) e--
        SE[s] = e
        if (!parse_groups(s)) return 0
    }
    return 1
}

# Splits a service into its 4-space key groups. A group owns the comments and
# blank lines in front of its key.
function parse_groups(s,   i, line, pend, g, key, k) {
    NG[s] = 0
    pend = 0
    for (i = SH[s] + 1; i <= SE[s]; i++) {
        line = L[i]
        if (blank(line)) { if (!pend) pend = i; continue }
        key = keyline(line)
        if (key != "") {
            g = ++NG[s]
            GK[s, g] = key
            GL[s, g] = i
            GS[s, g] = pend ? pend : i
            if (g > 1) GE[s, g - 1] = GS[s, g] - 1
            k = index(substr(line, 5), ":")
            GV[s, g] = scalar(substr(line, 5 + k))
            pend = 0
        } else if (NG[s] == 0) {
            layout("service " SN[s] " has content before its first key")
            return 0
        } else {
            pend = 0
        }
    }
    if (NG[s] > 0) GE[s, NG[s]] = SE[s]
    return 1
}

function gfind(s, key,   g) {
    for (g = 1; g <= NG[s]; g++) if (GK[s, g] == key) return g
    return 0
}

# The items of a flow list such as ["5335:5335", "5335:5335/udp"] into ITV[]; returns their number, or
# -1 when the text is anything else
function flow_items(text,   n, parts, i) {
    text = trim(text)
    if (substr(text, 1, 1) != "[" || substr(text, length(text), 1) != "]") return -1
    text = substr(text, 2, length(text) - 2)
    if (index(text, "[") > 0 || index(text, "{") > 0) return -1
    if (trim(text) == "") return 0
    n = split(text, parts, ",")
    for (i = 1; i <= n; i++) ITV[i] = scalar(parts[i])
    return n
}

# The items of a group written as a block list or as a flow list (-1 for anything else)
function list_items(s, g,   n) {
    n = items(s, g)
    if (n < 0) n = flow_items(GV[s, g])
    return n
}

# The items of a plain block list into ITV[]/ITL[]; returns their number, or -1
# when the group is anything else (a flow list, a nested map, a scalar)
function items(s, g,   i, line, n) {
    n = 0
    if (GV[s, g] != "") return -1
    for (i = GL[s, g] + 1; i <= GE[s, g]; i++) {
        line = L[i]
        if (blank(line)) continue
        if (line ~ /^[ ]*-[ ]+[^ ]/) {
            n++
            ITV[n] = scalar(substr(line, index(line, "-") + 1))
            ITL[n] = i
            continue
        }
        return -1
    }
    return n
}

# How a "ports:" entry publishes a port: on every interface, on loopback, other
# (exact matches only: 19115 is not 9115, and a comment is not an entry)
function port_form(v, p) {
    if (v == p ":" p || v == p ":" p "/tcp" || v == "0.0.0.0:" p ":" p || v == "0.0.0.0:" p ":" p "/tcp" || v == "[::]:" p ":" p) return "all"
    if (v == "127.0.0.1:" p ":" p || v == "127.0.0.1:" p ":" p "/tcp" || v == "[::1]:" p ":" p) return "loop"
    return "other"
}

# The pairs of a flat flow mapping such as {max-size: "10m", max-file: "3"} into FP[]; returns how
# many there are, or -1 for anything else (nested, a list, an empty key, a repeated key)
function flow_pairs(text,   n, parts, i, k, key, c) {
    split("", FP)
    text = trim(text)
    if (substr(text, 1, 1) != "{" || substr(text, length(text), 1) != "}") return -1
    text = substr(text, 2, length(text) - 2)
    if (index(text, "{") > 0 || index(text, "}") > 0 || index(text, "[") > 0 || index(text, "]") > 0) return -1
    n = split(text, parts, ",")
    c = 0
    for (i = 1; i <= n; i++) {
        k = index(parts[i], ":")
        if (k < 2) return -1
        key = scalar(substr(parts[i], 1, k - 1))
        if (key == "" || (key in FP)) return -1
        FP[key] = scalar(substr(parts[i], k + 1))
        c++
    }
    return c
}

# True when a flow mapping is exactly the json-file options: {max-size: "10m", max-file: "3"}
function flow_opts_ok(text) {
    return (flow_pairs(text) == 2 && FP["max-size"] == "10m" && FP["max-file"] == "3")
}

# True when a flow mapping is the whole logging block, the keys in either order:
# {driver: json-file, options: {max-size: "10m", max-file: "3"}}
function flow_logging_ok(text,   t, a, b, inner) {
    text = trim(text)
    if (substr(text, 1, 1) != "{" || substr(text, length(text), 1) != "}") return 0
    t = substr(text, 2, length(text) - 2)
    if (!match(t, /options[ ]*:[ ]*[{][^{}]*[}]/)) return 0
    a = RSTART; b = RLENGTH
    inner = substr(t, a, b)
    inner = substr(inner, index(inner, "{"))
    if (!flow_opts_ok(inner)) return 0
    t = "{" substr(t, 1, a - 1) "options: x" substr(t, a + b) "}"
    return (flow_pairs(t) == 2 && FP["driver"] == "json-file" && FP["options"] == "x")
}

# True when the lines a..b hold nothing but blanks and comments
function block_empty(a, b,   i) {
    for (i = a; i <= b; i++) if (!blank(L[i])) return 0
    return 1
}

# True when a block is exactly the json-file driver with 3 files of 10m. The options may be
# written as a block or, as on the live Pi, as a flow mapping: options: {max-size: "10m", max-file: "3"}
function logging_block_ok(a, b,   i, line, k, v, d, sz, nf) {
    d = ""; sz = ""; nf = ""
    for (i = a; i <= b; i++) {
        line = trim(L[i])
        if (line == "" || substr(line, 1, 1) == "#") continue
        k = line
        sub(/:.*$/, "", k)
        v = scalar(substr(line, length(k) + 2))
        if (k == "driver") d = v
        else if (k == "max-size") sz = v
        else if (k == "max-file") nf = v
        else if (k == "options") {
            if (v != "") {
                if (!flow_opts_ok(v)) return 0
                sz = FP["max-size"]; nf = FP["max-file"]
            }
        } else return 0
    }
    return (d == "json-file" && sz == "10m" && nf == "3")
}

#-------------------------------------------------------------------------------
# Rules
#-------------------------------------------------------------------------------
function load_image(s,   g) {
    g = gfind(s, "image")
    if (g) IMG[s] = GV[s, g]
    return g
}

# True when a service has a --web.console.* flag that rule_prometheus cannot take out: in a command that is
# not a plain block list (a string, a flow list, a block scalar), in any other key, or as an item that is not
# one flag written with "=".
function prom_console_stuck(s,   gc, n, k, i, line) {
    split("", DELL)
    gc = gfind(s, "command")
    if (gc) {
        n = items(s, gc)
        for (k = 1; k <= n; k++) {
            if (starts(ITV[k], "--web.console.libraries=") || starts(ITV[k], "--web.console.templates=")) DELL[ITL[k]] = 1
        }
    }
    for (i = SH[s] + 1; i <= SE[s]; i++) {
        line = L[i]
        if (!blank(line) && index(line, "--web.console.") > 0 && !(i in DELL)) return 1
    }
    return 0
}

function rule_image(s,   name, g, img) {
    name = SN[s]
    g = load_image(s)
    if (!g) return
    img = IMG[s]
    if (mode == "list" || !(name in ST)) return
    if (ST[name] == "current") { IMGOK[s] = 1; return }
    if (ST[name] == "custom") {
        say("custom", name, "image " img " is not a tag this repo knows - left alone")
        return
    }
    if (name in PIN) {
        # An image moves only together with the rest of its definition: with console flags that could not be taken out
        # the image stays, and update.sh does not pull it
        if (name == "prometheus" && prom_console_stuck(s)) {
            say("held", name, "image " img " stays: its command has --web.console flags in a form this repo cannot edit - " \
                "take them out by hand, then run update.sh again")
            return
        }
        repl(GL[s, g], "    image: " PIN[name])
        say("migrated", name, "image " img " -> " PIN[name])
        IMGOK[s] = 1
    } else {
        say("pending", name, "image " img " is moved to " unbound_pin " by update.sh's checked Unbound swap")
    }
}

# ping, speedtest: nothing published; Prometheus reaches them on the network
function rule_expose(s, port,   name, g, n, i, f, gone, kept, e, m, last) {
    name = SN[s]
    g = gfind(s, "ports")
    if (!g) return
    n = items(s, g)
    if (n < 0) { say("custom", name, "ports: not a plain list - left alone"); return }
    gone = 0; kept = 0
    for (i = 1; i <= n; i++) {
        f = port_form(ITV[i], port)
        if (f == "all") { gone++; del(ITL[i]) }
        else {
            kept++
            if (f == "other") say("custom", name, "published port " ITV[i] " is not a known pattern - left alone")
        }
    }
    if (gone == 0) return
    if (kept == 0) del_range(GS[s, g], GE[s, g])
    say("migrated", name, "port " port " is no longer published on every interface (expose only)")
    e = gfind(s, "expose")
    if (e) {
        m = items(s, e)
        if (m < 0) return
        for (i = 1; i <= m; i++) if (ITV[i] == port) return
        last = (m > 0) ? ITL[m] : GL[s, e]
        add_after(last, pre_of(L[last]) (m > 0 ? "" : "  ") "- " port)
    } else {
        add_after(GE[s, g], "    expose:\n      - " port)
    }
}

function known_flag(v) {
    return (v == "--path.procfs=/host/proc" || v == "--path.sysfs=/host/sys" || v == "--path.rootfs=/rootfs" \
        || v == IGN || starts(v, IGN "=") || starts(v, "--collector.filesystem.mount-points-exclude="))
}

# The comment that ends a list item line, with the blanks in front of it, else "" (the text inside a
# quoted scalar is skipped, so a "#" in it is not taken for one)
function comment_of(line,   t, c, q) {
    t = line
    sub(/^[ ]*-[ ]+/, "", t)
    c = substr(t, 1, 1)
    if (c == "\"" || c == SQ) {
        q = index(substr(t, 2), c)
        if (q == 0) return ""
        t = substr(t, q + 2)
    }
    if (match(t, /[ \t]+#.*$/)) return substr(t, RSTART)
    return ""
}

# An exporter port that is open on every interface -> 127.0.0.1 only (Prometheus reaches the exporter
# over the Docker network). The forms are the exact ones port_form knows, and a comment on the line
# is kept; any other entry is reported and left alone.
function rule_loopback(s, port,   name, g, n, i, f) {
    name = SN[s]
    g = gfind(s, "ports")
    if (!g) return
    n = items(s, g)
    if (n < 0) { say("custom", name, "ports: not a plain list - left alone"); return }
    for (i = 1; i <= n; i++) {
        f = port_form(ITV[i], port)
        if (f == "all") {
            repl(ITL[i], pre_of(L[ITL[i]]) "- \"127.0.0.1:" port ":" port "\"" comment_of(L[ITL[i]]))
            say("migrated", name, "port " port " is bound to 127.0.0.1 (it was open on every interface)")
        } else if (f == "other") {
            say("custom", name, "published port " ITV[i] " is not a known pattern - left alone")
        }
    }
}

# nodeexp: loopback port, no privileged mode, the current flag name
function rule_nodeexp(s,   name, n, i, v, il, pre, rx, flags_known, has_root, priv, gp, gc, gv, k, shape, old_flag, mig, would) {
    name = SN[s]
    rule_loopback(s, 9100)

    gp = gfind(s, "privileged")
    priv = (gp && GV[s, gp] == "true")
    gc = gfind(s, "command")
    flags_known = 1; old_flag = 0; has_root = 0
    if (gc) {
        n = items(s, gc)
        if (n < 0) flags_known = 0
        else for (i = 1; i <= n; i++) {
            v = ITV[i]
            if (v == "--path.rootfs=/rootfs") has_root = 1
            if (v == IGN || starts(v, IGN "=")) old_flag = 1
            if (v == IGN) { i++; continue }
            if (!known_flag(v)) flags_known = 0
        }
    }
    gv = gfind(s, "volumes")
    would = priv || old_flag
    if (gv) {
        n = items(s, gv)
        for (i = 1; i <= n; i++) if (ITV[i] == "/:/rootfs:ro") would = 1
    }
    if (!(s in IMGOK)) {
        if (would) say("custom", name, "image is not a pinned tag - its privileged mode, volumes and flags were left alone")
        return
    }

    mig = 0
    if (old_flag && flags_known) {
        n = items(s, gc)
        for (i = 1; i <= n; i++) {
            v = ITV[i]
            if (!(v == IGN || starts(v, IGN "="))) continue
            il = ITL[i]
            pre = pre_of(L[il])
            if (v == IGN) {
                if (i == n) { say("custom", name, "the deprecated ignored-mount-points flag is the last item and has no pattern after it - left alone"); break }
                rx = ITV[i + 1]
            } else {
                rx = substr(v, length(IGN) + 2)
            }
            # Refused before anything is queued: an argument taken out with its flag left in place would stop nodeexp
            if (index(rx, SQ) > 0) { say("custom", name, "exclude pattern has a quote in it - left alone"); break }
            if (v == IGN) del(ITL[i + 1])
            k = (rx == OLDRE)
            if (k) rx = NEWRE
            repl(il, pre "- " SQ "--collector.filesystem.mount-points-exclude=" rx SQ)
            if (!has_root) add_before(il, pre "- " SQ "--path.rootfs=/rootfs" SQ)
            say("migrated", name, "deprecated ignored-mount-points flag -> mount-points-exclude" (k ? "" : " (your own pattern kept)"))
            mig = 1
            break
        }
    } else if (old_flag) {
        say("custom", name, "command has flags this repo does not know - left alone")
    }

    if (gv) {
        n = items(s, gv)
        for (i = 1; i <= n; i++) {
            if (ITV[i] == "/:/rootfs:ro") {
                repl(ITL[i], pre_of(L[ITL[i]]) "- /:/rootfs:ro,rslave")
                say("migrated", name, "/:/rootfs:ro -> /:/rootfs:ro,rslave")
            }
        }
    }

    if (priv) {
        shape = 1
        for (k = 1; k <= NG[s]; k++) {
            if (GK[s, k] !~ /^(image|container_name|restart|privileged|ports|command|volumes|expose|networks|links|depends_on|logging|labels)$/) shape = 0
        }
        if (gv) {
            n = items(s, gv)
            if (n < 0) shape = 0
            for (i = 1; i <= n; i++) {
                v = ITV[i]
                if (!(v == "/etc/localtime:/etc/localtime:ro" || v == "/proc:/host/proc:ro" || v == "/sys:/host/sys:ro" \
                    || v == "/:/rootfs:ro" || v == "/:/rootfs:ro,rslave")) shape = 0
            }
        }
        if (shape && flags_known) {
            del_range(GS[s, gp], GE[s, gp])
            say("migrated", name, "no longer privileged (it needs only /proc, /sys and /:/rootfs:ro,rslave)")
        } else {
            say("custom", name, "privileged: true kept - the service has settings this repo does not know")
        }
    }
}

# prometheus: the console flags point at files Prometheus 3 no longer ships. A service whose flags cannot all be
# taken out is left exactly as it is (rule_image held the image of a floating tag back; this reports an image that
# is already current)
function rule_prometheus(s,   name, g, n, i, v, gone) {
    name = SN[s]
    if (!(s in IMGOK)) return
    if (prom_console_stuck(s)) {
        say("custom", name, "the command has --web.console flags in a form this repo cannot edit - take them out by hand")
        return
    }
    g = gfind(s, "command")
    if (!g) return
    n = items(s, g)
    if (n < 0) return
    gone = 0
    for (i = 1; i <= n; i++) {
        v = ITV[i]
        if (starts(v, "--web.console.libraries=") || starts(v, "--web.console.templates=")) { del(ITL[i]); gone++ }
    }
    if (gone > 0) say("migrated", name, "removed the --web.console.* flags (Prometheus 3 no longer ships the consoles)")
}

# What is wrong with the healthcheck of a klutchell Unbound, as faults (see add_fault). The image is distroless: a
# shell form (CMD-SHELL, or a plain string, which Compose hands to a shell) can never run. And this build's drill
# reads "-p 5335" only before "@127.0.0.1": in the reverse order it asks port 53 and the container shows
# unhealthy while DNS works.
function hc_faults(s,   g, i, line, t, ci, in_test, text, shell, v, n, w, pp, at, has_drill) {
    g = gfind(s, "healthcheck")
    if (!g) return
    text = ""; shell = 0
    if (GV[s, g] != "") {
        text = GV[s, g]
    } else {
        ci = 0; in_test = 0
        for (i = GL[s, g] + 1; i <= GE[s, g]; i++) {
            line = L[i]
            if (blank(line)) continue
            if (!ci) ci = indent(line)
            t = trim(line)
            sub(/[ \t]+#.*$/, "", t)
            if (indent(line) == ci && t ~ /^[A-Za-z_]+:/) {
                in_test = starts(t, "test:")
                if (in_test) {
                    v = trim(substr(t, 6))
                    if (v != "" && substr(v, 1, 1) != "[") shell = 1
                    text = text " " v
                }
            } else if (in_test) {
                text = text " " t
            }
        }
    }
    if (index(text, "CMD-SHELL") > 0) shell = 1
    gsub(/\[/, " ", text); gsub(/\]/, " ", text); gsub(/,/, " ", text); gsub(/"/, " ", text); gsub(SQ, " ", text)
    n = split(text, w, " ")
    pp = 0; at = 0; has_drill = 0
    for (i = 1; i <= n; i++) {
        if (w[i] == "drill") has_drill = 1
        if (!pp && starts(w[i], "-p")) pp = i
        if (!at && starts(w[i], "@")) at = i
    }
    if (shell) add_fault("its healthcheck is a shell command (CMD-SHELL or a plain string) and this image has no shell, so it can never pass")
    if (has_drill && at && (!pp || at < pp)) add_fault("its healthcheck does not put -p 5335 ahead of the server, so drill asks port 53 and the container shows unhealthy while DNS works")
}

function add_fault(text) {
    NUF++
    if (UF == "") UF = text
    else UF = UF "; " text
}

# A ports: entry that publishes Unbound's 5335 on every interface (udp too, or the bare container port)
function pub5335(v) {
    sub(/\/udp$/, "", v)
    if (v == "5335" || v == "5335/tcp") return 1
    return (port_form(v, 5335) == "all")
}

# What is wrong with a klutchell Unbound's definition, into UF ("; " between the faults); returns how many. A
# resolver that answers the whole network, a healthcheck that can never pass, or settings that are not the ones
# its container loads (the image takes them from the ./unbound/custom.conf.d mount).
function unbound_faults(s,   g, n, i, mounted) {
    UF = ""; NUF = 0
    g = gfind(s, "ports")
    if (g) {
        n = list_items(s, g)
        for (i = 1; i <= n; i++) {
            if (pub5335(ITV[i])) { add_fault("5335 is published on every interface (Unbound answers the whole network; it belongs inside Docker only)"); break }
        }
    }
    hc_faults(s)
    mounted = 0
    g = gfind(s, "volumes")
    if (g) {
        n = list_items(s, g)
        for (i = 1; i <= n; i++) if (index(ITV[i], "/etc/unbound/custom.conf.d") > 0) mounted = 1
    }
    if (!mounted) add_fault("./unbound/custom.conf.d is not mounted at /etc/unbound/custom.conf.d, so the settings update.sh checks are not the ones Unbound loads")
    return NUF
}

# True when the Unbound service holds only what the template's definition (kl) or the old one's has: its keys,
# restart policy, network, mounts, healthcheck and logging. kl: the klutchell image takes its settings from
# ./unbound/custom.conf.d, which must be mounted (the checks run on that directory), the audit shim is the live
# Pi's own leftover, and a published 5335 is the one extra it may carry - a fault unbound_faults names.
function unbound_shape(s, kl,   shape, k, g, n, i, v, mounted, keys) {
    shape = 1
    keys = "^(image|restart|healthcheck|volumes|logging|networks)$"
    if (kl) keys = "^(image|restart|healthcheck|volumes|logging|networks|ports)$"
    for (k = 1; k <= NG[s]; k++) if (GK[s, k] !~ keys) shape = 0
    g = gfind(s, "restart")
    if (g && GV[s, g] != "always" && GV[s, g] != "unless-stopped") shape = 0
    g = gfind(s, "networks")
    if (g) {
        n = items(s, g)
        if (n < 0) shape = 0
        for (i = 1; i <= n; i++) if (ITV[i] != "back-tier") shape = 0
    }
    mounted = 0
    g = gfind(s, "volumes")
    if (g) {
        n = items(s, g)
        if (n < 0) shape = 0
        for (i = 1; i <= n; i++) {
            v = ITV[i]
            if (v == "/etc/localtime:/etc/localtime:ro") continue
            if (!kl && v == "./unbound/unbound.conf:/opt/unbound/etc/unbound/unbound.conf:ro") continue
            if (kl && v == "./unbound/custom.conf.d:/etc/unbound/custom.conf.d:ro") { mounted = 1; continue }
            if (kl && v == "./unbound/audit-shim.conf:/opt/unbound/etc/unbound/unbound.conf:ro") continue
            shape = 0
        }
    }
    if (kl && !mounted) shape = 0
    g = gfind(s, "ports")
    if (g) {
        n = list_items(s, g)
        if (n < 0) shape = 0
        for (i = 1; i <= n; i++) if (!pub5335(ITV[i])) shape = 0
    }
    g = gfind(s, "healthcheck")
    if (g) {
        k = 0
        for (i = GL[s, g] + 1; i <= GE[s, g]; i++) if (index(L[i], "drill") > 0) k = 1
        if (!k) shape = 0
    }
    g = gfind(s, "logging")
    if (g) {
        if (!(GV[s, g] == "*logging" || (GV[s, g] == "" && logging_block_ok(GL[s, g] + 1, GE[s, g])) || flow_logging_ok(GV[s, g]))) shape = 0
    }
    return shape
}

# The template's Unbound block in place of the service's own
function replace_unbound(s, img, how,   block, line) {
    block = ""
    while ((getline line < unbound_src) > 0) {
        if (block == "") block = line
        else block = block "\n" line
    }
    close(unbound_src)
    if (block == "") { say("custom", "unbound", "the template's Unbound block was not found - left alone"); return }
    del_range(SH[s], SE[s])
    add_before(SH[s], block)
    say("migrated", "unbound", "image " img " -> " unbound_pin " (the template's definition replaces " how ")")
}

# unbound: the template's klutchell block replaces the abandoned mvance definition, and a klutchell definition on a
# floating tag that has a fault (unbound_faults) - in the checked swap only (do_unbound), which verifies the result
# and rolls back. A definition of any other shape is never guessed at: it is reported and its image stays, so the
# swap is blocked before anything stops (a repinned image under a healthcheck that cannot pass would be rolled
# back, and the rollback would wait on the same healthcheck: a DNS blip at every update). A pinned klutchell with
# a fault is only reported: recreating it belongs to the swap, which a pinned image never enters.
function rule_unbound(s,   name, g, n, i, img, kl, nf, shape, template) {
    name = "unbound"
    img = IMG[s]
    kl = (repo_of(img) == repo_of(unbound_pin))
    nf = 0
    if (kl) nf = unbound_faults(s)
    if (ST[name] == "old") {
        template = "the old template's"
        if (kl) template = "the template's"
        shape = unbound_shape(s, kl)
        if (!shape) {
            UNBOUND_HELD = 1
            say("custom", name, "image " img " with a definition that is not " template " - left alone (replace it by hand: unbound/ROLLBACK.txt)")
            return
        }
        if (kl && nf == 0) { rule_image(s); return }
        UNBOUND_HELD = 1
        if (!DO_UNBOUND) {
            if (nf > 0) say("pending", name, "image " img " is moved to " unbound_pin " by update.sh's checked Unbound swap, which also replaces the definition: " UF)
            else say("pending", name, "image " img " is moved to " unbound_pin " by update.sh's checked Unbound swap")
            return
        }
        if (nf > 0) replace_unbound(s, img, "the block: " UF)
        else replace_unbound(s, img, "the old block")
        return
    }
    if (ST[name] == "custom") { rule_image(s); return }
    if (nf > 0) {
        say("custom", name, "definition problem: " UF " - left alone, because fixing it recreates the resolver outside its checked sequence " \
            "(replace the block with the unbound: service of docker-compose.security.yml, then recreate it and restart Pi-hole: unbound/ROLLBACK.txt)")
    }
    g = gfind(s, "volumes")
    if (g) {
        n = items(s, g)
        for (i = 1; i <= n; i++) {
            if (index(ITV[i], ":/opt/unbound/etc/unbound/unbound.conf") > 0) say("shim", name, ITV[i])
        }
    }
}

#-------------------------------------------------------------------------------
function rule_logging(s,   name, g, v) {
    name = SN[s]
    g = gfind(s, "logging")
    if (g) {
        v = GV[s, g]
        if (v == "*logging") {
            if (anchor != "ok") say("custom", name, "logging: *logging does not point at a json-file 10m x 3 anchor - left alone")
            return
        }
        if (v == "" && logging_block_ok(GL[s, g] + 1, GE[s, g])) return
        if (flow_logging_ok(v)) return
        say("custom", name, "log options differ from json-file 10m x 3 - left alone")
        return
    }
    if (anchor == "bad") {
        add_after(SE[s], "    logging:\n      driver: json-file\n      options:\n        max-size: \"10m\"\n        max-file: \"3\"")
    } else {
        add_after(SE[s], "    logging: *logging")
        need_anchor = 1
    }
    say("migrated", name, "log limits added (json-file, 3 files of 10m)")
}

# unbound: missing log limits are added only while the checked swap moves a
# floating tag (do_unbound; the swap writes the template's block over a retired
# image, which has its limits already). Any other edit would recreate the
# resolver outside that sequence, so a current Unbound without them is reported.
# A custom image or a pending move is reported by rule_image.
function unbound_logging(s) {
    if (gfind(s, "logging")) { rule_logging(s); return }
    if (DO_UNBOUND && ST["unbound"] == "old") { rule_logging(s); return }
    if (ST["unbound"] == "current") {
        say("custom", "unbound", "no log limits - left alone, because adding them restarts the resolver outside its " \
            "checked sequence (give it the other services' logging: block, then recreate it and restart Pi-hole)")
    }
}

# The x-logging anchor: "ok" (exactly 10m x 3, written as a block, with flow-style options as on
# the live Pi, or all as one flow mapping), "bad" (another x-logging, or an anchor named like ours
# that says something else) or "none"
function find_anchor(   i, j, last, v) {
    anchor = "none"
    for (i = 1; i <= nl; i++) {
        if (L[i] ~ /^x-logging:/) {
            last = nl
            for (j = i + 1; j <= nl; j++) if (L[j] ~ /^[^ #]/) { last = j - 1; break }
            v = L[i]
            if (v ~ /^x-logging:[ ]+&logging[ ]*(#.*)?$/ && logging_block_ok(i + 1, last)) anchor = "ok"
            else if (v ~ /^x-logging:[ ]+&logging[ ]+[{]/) {
                sub(/^x-logging:[ ]+&logging[ ]+/, "", v)
                anchor = (flow_logging_ok(scalar(v)) && block_empty(i + 1, last)) ? "ok" : "bad"
            } else anchor = "bad"
            return
        }
    }
}

function add_anchor(   i, pos) {
    pos = 0
    for (i = 1; i <= nl; i++) {
        if (L[i] ~ /^[^ #]/ && L[i] !~ /^(---|\.\.\.)/) { pos = i; break }
    }
    if (!pos) return
    while (pos > 1 && L[pos - 1] ~ /^#/) pos--
    add_before(pos, "x-logging: &logging\n  driver: json-file\n  options:\n    max-size: \"10m\"\n    max-file: \"3\"\n")
}

function emit(   i, text) {
    for (i = 1; i <= nl; i++) {
        if (i in BEF) print BEF[i] > out
        if (!(i in DEL)) {
            text = L[i]
            if (i in REP) text = REP[i]
            print text > out
        }
        if (i in AFT) print AFT[i] > out
    }
    close(out)
}

BEGIN {
    SQ = "\047"
    IGN = "--collector.filesystem.ignored-mount-points"
    OLDRE = "^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/containers|rootfs/var/lib/docker/overlay2|rootfs/run/docker/netns|rootfs/var/lib/docker/aufs)($$|/)"
    NEWRE = "^/(sys|proc|dev|host|etc|rootfs/var/lib/docker/.+)($$|/)"
    DO_UNBOUND = (do_unbound == "1")
    split_pairs(imgstate, ST)
    split_pairs(repin, PIN)
    split_pairs(managed, MANAGED)
}
{ L[NR] = $0; if (index($0, "\r") > 0) crlf = 1 }
END {
    nl = NR
    if (nl == 0) exit 0
    if (crlf) { layout("Windows line endings"); exit 0 }
    if (!discover()) exit 0
    find_anchor()
    if (mode == "list") {
        for (s = 1; s <= ns; s++) if (load_image(s)) printf "%s\t%s\n", SN[s], IMG[s]
        exit 0
    }
    for (s = 1; s <= ns; s++) {
        load_image(s)
        if (SN[s] == "unbound") rule_unbound(s)
        else rule_image(s)
    }
    for (s = 1; s <= ns; s++) {
        if (SN[s] == "ping") rule_expose(s, 9115)
        else if (SN[s] == "speedtest") rule_expose(s, 9798)
        else if (SN[s] == "nodeexp") rule_nodeexp(s)
        else if (SN[s] == "pihole-exporter") rule_loopback(s, 9617)
        else if (SN[s] == "prometheus") rule_prometheus(s)
        if (SN[s] in MANAGED) {
            if (SN[s] != "unbound") rule_logging(s)
            else if (!UNBOUND_HELD) unbound_logging(s)
        }
    }
    if (need_anchor && anchor == "none") add_anchor()
    if (nedits > 0) emit()
}
AWK
)

#===============================================================================
# Helpers
#===============================================================================

# The template's Unbound service with the comments in front of it, as it should
# appear in a base file
_dsm_unbound_block() {
    local template="$1"
    awk '
        /^services:/ { in_services = 1; next }
        /^[^ #]/     { in_services = 0 }
        !in_services { next }
        /^  #/       { pending = pending $0 "\n"; next }
        /^$/         { if (found) exit; pending = ""; next }
        /^  [A-Za-z0-9_.-]+:/ {
            name = $1; sub(/:.*/, "", name)
            if (name == "unbound") { found = 1; printf "%s", pending; print }
            pending = ""
            next
        }
        { pending = ""; if (found) print }
    ' "${template}"
}

_dsm_template_file() {
    local dir
    if declare -F ds_security_assets_dir >/dev/null 2>&1; then
        dir="$(ds_security_assets_dir)"
    else
        dir="${DS_STACK_ASSETS_DIR:-${DSM_DEFAULT_ASSETS_DIR}}"
    fi
    echo "${dir}/docker-compose.security.yml"
}

# Print "<service><TAB><image>" for the services of a compose file
_dsm_list_images() {
    awk -v mode=list "${_DSM_AWK}" "$1"
}

#-------------------------------------------------------------------------------
# Function: _dsm_transform <compose> <out> <do_unbound 0|1>
# Runs the rewriter. Writes the migrated file to <out> (left empty when there
# is nothing to change) and prints the report lines.
#-------------------------------------------------------------------------------
_dsm_transform() {
    local compose="$1" out="$2" do_unbound="$3"
    local svc image state pinned states="" pins="" managed="" block_file=""

    while IFS= read -r svc; do
        managed+="${svc}=1 "
    done < <(ds_stack_services)

    while IFS=$'\t' read -r svc image; do
        [[ -n "${svc}" ]] || continue
        # ntopng's image is built on the Pi: it is never judged or repinned here (its logging block is
        # still edited by the log-limit rule, which reads the service name, not this list)
        [[ "${svc}" != "ntopng" ]] || continue
        pinned="$(ds_stack_image "${svc}")" || continue
        state="$(ds_image_state "${svc}" "${image}")"
        states+="${svc}=${state} "
        if [[ "${state}" == "old" && ( "${svc}" != "unbound" || "${do_unbound}" == "1" ) ]]; then
            pins+="${svc}=${pinned} "
        fi
    done < <(_dsm_list_images "${compose}")

    if [[ "${do_unbound}" == "1" ]]; then
        block_file="$(mktemp)" || return 1
        _dsm_unbound_block "$(_dsm_template_file)" > "${block_file}" 2>/dev/null
    fi

    : > "${out}"
    awk -v mode=run -v out="${out}" -v imgstate="${states}" -v repin="${pins}" -v managed="${managed}" \
        -v do_unbound="${do_unbound}" -v unbound_pin="${DS_UNBOUND_IMAGE}" \
        -v unbound_src="${block_file:-/dev/null}" "${_DSM_AWK}" "${compose}"
    [[ -z "${block_file}" ]] || rm -f "${block_file}"
    return 0
}

#-------------------------------------------------------------------------------
# Function: ds_migrate_compose <dir> <label> [--unbound] [--check]
# Migrates <dir>/docker-compose.yml and prints what it did and what it left
# alone. Without --unbound a known-old Unbound is only reported: replacing it
# is the job of the checked swap in security_stack.sh. With --check nothing is
# written; DSM_CHANGES counts what would change.
# Returns 1 when Docker Compose rejected the result (the original is restored).
#-------------------------------------------------------------------------------
ds_migrate_compose() {
    local dir="$1" label="$2"
    shift 2
    local compose="${dir}/docker-compose.yml"
    local do_unbound=0 check=0 flag tmp kind svc msg
    DSM_CHANGES=0
    DSM_LEFT_ALONE=0
    DSM_REPORT=""

    for flag in "$@"; do
        case "${flag}" in
            --unbound) do_unbound=1 ;;
            --check) check=1 ;;
            *) ;;
        esac
    done
    [[ -f "${compose}" ]] || return 0

    tmp="$(mktemp)" || return 1
    DSM_REPORT="$(_dsm_transform "${compose}" "${tmp}" "${do_unbound}")"

    while IFS=$'\t' read -r kind svc msg; do
        case "${kind}" in
            migrated | pending)
                DSM_CHANGES=$((DSM_CHANGES + 1))
                if [[ "${check}" == "1" ]]; then
                    _dsh_warn "${label}: ${svc}: ${msg} (update.sh brings it forward)"
                else
                    _dsh_info "${label}: ${svc}: ${msg}"
                fi
                ;;
            custom | layout | held)
                DSM_LEFT_ALONE=$((DSM_LEFT_ALONE + 1))
                _dsh_warn "${label}: ${svc}: ${msg}"
                ;;
            shim)
                _dsh_info "${label}: ${svc}: the volume \"${msg}\" is the old audit shim - pi-audit.sh no longer needs it"
                _dsh_fix "delete that line from the unbound service in ${compose}, then: cd ${dir} && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole"
                ;;
            *) ;;
        esac
    done <<<"${DSM_REPORT}"

    if [[ ! -s "${tmp}" ]]; then
        rm -f "${tmp}"
        return 0
    fi
    if [[ "${check}" == "1" ]]; then
        rm -f "${tmp}"
        return 0
    fi
    _dsh_compose_commit "${dir}" "${tmp}"
}

# Monitoring stack (~/internet-monitoring) without the Unbound swap
ds_migrate_monitoring() {
    ds_migrate_compose "$(ds_monitoring_dir)" "internet-monitoring" "$@"
}

#-------------------------------------------------------------------------------
# Function: ds_migration_held_services <dir>
# Prints, one per line, the services of <dir>/docker-compose.yml whose image the
# migration holds back (kind "held"): their definition cannot move to the newer
# image, so no newer image may be pulled under them - Compose would recreate the
# service on it at the next "up". Reads only; prints nothing for a file it
# cannot read.
#-------------------------------------------------------------------------------
ds_migration_held_services() {
    local compose="$1/docker-compose.yml" tmp kind svc
    [[ -f "${compose}" ]] || return 0
    tmp="$(mktemp)" || return 0
    while IFS=$'\t' read -r kind svc _; do
        if [[ "${kind}" == "held" ]]; then
            printf '%s\n' "${svc}"
        fi
    done < <(_dsm_transform "${compose}" "${tmp}" 0)
    rm -f "${tmp}"
    return 0
}
