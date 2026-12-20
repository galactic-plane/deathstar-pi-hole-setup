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
#                nodeexp    9100 on every interface -> 127.0.0.1; privileged:
#                           true dropped; "/:/rootfs:ro" -> ":ro,rslave"; the
#                           deprecated ignored-mount-points flag ->
#                           mount-points-exclude (plus --path.rootfs)
#                prometheus the --web.console.* flags, gone in Prometheus 3
#                every      no log limits -> "logging: *logging" (json-file,
#                service    10m x 3) and the x-logging anchor it points at.
#                of ours    "Of ours" is the services in stack_versions.sh plus
#                           ntopng; a service this repo does not manage is
#                           never edited (the Docker daemon default in
#                           daemon.json caps its logs whenever it is recreated)
#                unbound    mvance/unbound-rpi, when the block is exactly the
#                           old template's shape -> the template's klutchell
#                           block (only with --unbound: it needs the swap
#                           sequence in security_stack.sh around it)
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
#                * Prometheus (9090), Grafana (3030) and Pi-hole (53/80/443) are
#                  never touched: they stay reachable from the LAN and tailnet.
#                * ntopng is never touched (built locally, never pulled).
#                * Backup first, validate with `docker compose config -q`,
#                  restore on rejection: _dsh_compose_commit in
#                  stack_hardening.sh, the same path as every other rewrite.
#                * Idempotent: a migrated file is a known-current file, so a
#                  second run changes nothing.
#
#              The parser reads block-style compose files with the layout
#              internet-pi writes (services at 2 spaces, keys at 4). It is a
#              line-based rewriter, not a YAML library: comments, quoting and
#              the order of keys in the user's file survive.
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
# kinds: migrated, pending, custom, shim, layout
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

# True when a block is exactly the json-file driver with 3 files of 10m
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
        else if (k != "options") return 0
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

# nodeexp: loopback port, no privileged mode, the current flag name
function rule_nodeexp(s,   name, g, n, i, v, f, il, pre, rx, flags_known, has_root, priv, gp, gc, gv, k, shape, old_flag, mig, would) {
    name = SN[s]
    g = gfind(s, "ports")
    if (g) {
        n = items(s, g)
        if (n < 0) say("custom", name, "ports: not a plain list - left alone")
        else for (i = 1; i <= n; i++) {
            f = port_form(ITV[i], 9100)
            if (f == "all") {
                repl(ITL[i], pre_of(L[ITL[i]]) "- \"127.0.0.1:9100:9100\"")
                say("migrated", name, "port 9100 is bound to 127.0.0.1 (it was open on every interface)")
            } else if (f == "other") {
                say("custom", name, "published port " ITV[i] " is not a known pattern - left alone")
            }
        }
    }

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
                if (i == n) break
                rx = ITV[i + 1]
                del(ITL[i + 1])
            } else {
                rx = substr(v, length(IGN) + 2)
            }
            if (index(rx, SQ) > 0) { say("custom", name, "exclude pattern has a quote in it - left alone"); break }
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

# prometheus: Prometheus 3 has no console flags and refuses to start with them
function rule_prometheus(s,   name, g, n, i, v, gone) {
    name = SN[s]
    g = gfind(s, "command")
    if (!g || !(s in IMGOK)) return
    n = items(s, g)
    if (n < 0) return
    gone = 0
    for (i = 1; i <= n; i++) {
        v = ITV[i]
        if (starts(v, "--web.console.libraries=") || starts(v, "--web.console.templates=")) { del(ITL[i]); gone++ }
    }
    if (gone > 0) say("migrated", name, "removed the --web.console.* flags (gone in Prometheus 3)")
}

# unbound: the klutchell image's own block replaces the abandoned mvance one
function rule_unbound(s,   name, g, n, i, v, shape, k, img, block, line) {
    name = "unbound"
    img = IMG[s]
    if (repo_of(img) != repo_of(unbound_pin) && ST[name] == "old") {
        UNBOUND_HELD = 1
        if (!DO_UNBOUND) {
            say("pending", name, "image " img " is moved to " unbound_pin " by update.sh's checked Unbound swap")
            return
        }
        shape = 1
        for (k = 1; k <= NG[s]; k++) {
            if (GK[s, k] !~ /^(image|restart|healthcheck|volumes|logging|networks)$/) shape = 0
        }
        g = gfind(s, "restart")
        if (g && GV[s, g] != "always" && GV[s, g] != "unless-stopped") shape = 0
        g = gfind(s, "networks")
        if (g) {
            n = items(s, g)
            if (n < 0) shape = 0
            for (i = 1; i <= n; i++) if (ITV[i] != "back-tier") shape = 0
        }
        g = gfind(s, "volumes")
        if (g) {
            n = items(s, g)
            if (n < 0) shape = 0
            for (i = 1; i <= n; i++) {
                v = ITV[i]
                if (!(v == "/etc/localtime:/etc/localtime:ro" || v == "./unbound/unbound.conf:/opt/unbound/etc/unbound/unbound.conf:ro")) shape = 0
            }
        }
        g = gfind(s, "healthcheck")
        if (g) {
            k = 0
            for (i = GL[s, g] + 1; i <= GE[s, g]; i++) if (index(L[i], "drill") > 0) k = 1
            if (!k) shape = 0
        }
        g = gfind(s, "logging")
        if (g) {
            if (!(GV[s, g] == "*logging" || (GV[s, g] == "" && logging_block_ok(GL[s, g] + 1, GE[s, g])))) shape = 0
        }
        if (!shape) {
            say("custom", name, "image " img " with a definition that is not the old template's - left alone (replace it by hand: unbound/ROLLBACK.txt)")
            return
        }
        block = ""
        while ((getline line < unbound_src) > 0) {
            if (block == "") block = line
            else block = block "\n" line
        }
        close(unbound_src)
        if (block == "") { say("custom", name, "the template's Unbound block was not found - left alone"); return }
        del_range(SH[s], SE[s])
        add_before(SH[s], block)
        say("migrated", name, "image " img " -> " unbound_pin " (the template's definition replaces the old block)")
        return
    }
    if (ST[name] == "old") { rule_image(s); return }
    if (ST[name] == "custom") { rule_image(s); return }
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

# The x-logging anchor: "ok" (exactly 10m x 3), "bad" (another x-logging, or an
# anchor named like ours that says something else) or "none"
function find_anchor(   i, j, last, first) {
    anchor = "none"
    for (i = 1; i <= nl; i++) {
        if (L[i] ~ /^x-logging:/) {
            last = nl
            for (j = i + 1; j <= nl; j++) if (L[j] ~ /^[^ #]/) { last = j - 1; break }
            if (L[i] ~ /^x-logging:[ ]+&logging[ ]*(#.*)?$/ && logging_block_ok(i + 1, last)) anchor = "ok"
            else anchor = "bad"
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
        # ntopng is built on the Pi and never rewritten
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
            custom | layout)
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
