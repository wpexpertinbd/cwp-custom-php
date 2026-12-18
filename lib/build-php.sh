#!/bin/bash
# build-php.sh — unified PHP-FPM builder for EL8.
# Replaces /root/build-php-fpm{83,84,85}-el8.sh.
#
# Arguments are env vars:
#   PHPMAJOR  e.g. 84
#   PHPVER    e.g. 8.4.21
#
# Design choices (set by boss 2026-05-27):
#  - Isolated libcurl 8.7.1 in /opt/curl-8.7.1, used ONLY at PHP build-time.
#    Never written to /usr/local/lib, never added to /etc/ld.so.conf.d.
#  - Preserves /opt/alt/php-fpmNN/usr/etc/php-fpm.d/users/*.conf on rebuild.
#  - Stops, rebuilds, restarts — production-safe upgrade flow.
#
# Sources CWP's GUI-generated configure recipe from:
#   /usr/local/cwp/.conf/php-fpm_conf/php{NN}{,_pre,_external}.conf

. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"
. "$(dirname "${BASH_SOURCE[0]}")/carry-config.sh"

# ---- pcre2 guard -------------------------------------------------------------
# CWP's pre-conf scripts rebuild pcre2 into /usr/local. The suPHP builds (main PHP
# in /usr/local, PHP Selector /opt/alt/phpNN) load that library at run time through
# their RPATH, so a pcre2 built without JIT kills them with "Unable to start pcre
# module" (s1.procobro, 2026-12-17: selector 8.2 down until pcre2 was rebuilt).
# Record which suPHP builds run regex before the pre-conf; if one stops, put the
# previous /usr/local pcre2 files back.
pcre2_files() {
    local f
    for f in /usr/local/lib/libpcre2* /usr/local/lib/pkgconfig/libpcre2* \
             /usr/local/include/pcre2.h /usr/local/include/pcre2posix.h \
             /usr/local/bin/pcre2-config /usr/local/bin/pcre2grep /usr/local/bin/pcre2test; do
        if [ -e "$f" ] || [ -L "$f" ]; then printf '%s\n' "$f"; fi
    done
}

suphp_regex_ok() {   # prints every suPHP php binary that starts and runs preg_match
    local b
    for b in /usr/local/bin/php /opt/alt/php[0-9][0-9]/usr/bin/php; do
        [ -x "$b" ] || continue
        if "$b" -n -r 'exit(preg_match("/a+/", "baa") === 1 ? 0 : 1);' >/dev/null 2>&1; then
            printf '%s\n' "$b" || return 1          # a failed write must not look like "not working"
        fi
    done
    return 0
}

pcre2_guard_begin() {   # <backup dir>
    local d="$1" files=()
    mkdir -p "$d"
    suphp_regex_ok > "${d}/regex-ok-before.txt" \
        || die "could not write ${d}/regex-ok-before.txt (disk full?) — nothing was changed"
    pcre2_files > "${d}/pcre2-files-before.txt" \
        || die "could not write ${d}/pcre2-files-before.txt (disk full?) — nothing was changed"
    mapfile -t files < "${d}/pcre2-files-before.txt"
    if [ "${#files[@]}" -gt 0 ]; then
        tar -czPf "${d}/pcre2.tgz" "${files[@]}" \
            || die "could not back up the /usr/local pcre2 files to ${d} — nothing was changed"
    fi
    log "pcre2 guard: $(wc -l < "${d}/regex-ok-before.txt") suPHP build(s) run regex now; /usr/local pcre2 saved in ${d}"
}

pcre2_jit_state() {
    local s=""
    if [ -x /usr/local/bin/pcre2test ]; then
        s="$(/usr/local/bin/pcre2test -C 2>/dev/null | grep -m1 -i 'just-in-time' | sed 's/^[[:space:]]*//' || true)"
    fi
    printf '%s' "${s:-pcre2 JIT state unknown}"
}

pcre2_regex_lost() {   # <backup dir> — suPHP builds that ran regex before but not now
    local d="$1"
    # An unreadable baseline must FAIL, never compare as "nothing was working before".
    [ -f "${d}/regex-ok-before.txt" ] && [ -r "${d}/regex-ok-before.txt" ] || return 1
    suphp_regex_ok > "${d}/regex-ok-after.txt" || return 1
    sort "${d}/regex-ok-before.txt" > "${d}/regex-ok-before.sorted" || return 1
    sort "${d}/regex-ok-after.txt"  > "${d}/regex-ok-after.sorted"  || return 1
    comm -23 "${d}/regex-ok-before.sorted" "${d}/regex-ok-after.sorted" | tr '\n' ' '
}

pcre2_guard_end() {   # <backup dir> <what ran>
    local d="$1" what="$2" lost f
    lost="$(pcre2_regex_lost "$d")" \
        || die "pcre2 guard: could not compare regex results in ${d} (disk full?) — check by hand: /opt/alt/phpNN/usr/bin/php -v"
    if [ -z "$lost" ]; then
        ok "pcre2 guard: every suPHP build still runs regex after ${what} ($(pcre2_jit_state))"
        return 0
    fi
    warn "pcre2 guard: ${what} broke regex in: ${lost}"
    warn "pcre2 guard: $(pcre2_jit_state) — putting the previous /usr/local pcre2 back"
    # 1) Archive the new files first. Nothing in /usr/local is touched unless this worked.
    local now=()
    mapfile -t now < <(pcre2_files)
    if [ "${#now[@]}" -gt 0 ]; then
        tar -czPf "${d}/replaced.tgz" "${now[@]}" \
            || die "pcre2 guard: could not save the new pcre2 files to ${d} (disk full?) — nothing was changed; restore by hand: tar -xzPf ${d}/pcre2.tgz && ldconfig"
    fi
    # 2) Put the previous files back over them (same names are overwritten in place).
    if [ -f "${d}/pcre2.tgz" ]; then
        tar -xzPf "${d}/pcre2.tgz" \
            || die "pcre2 guard: restore failed — run by hand: tar -xzPf ${d}/pcre2.tgz && ldconfig (new files: ${d}/replaced.tgz)"
    fi
    # 3) Files the pre-conf ADDED (not there before) shadow the old ones: remove only
    #    those, by exact name; each one is in replaced.tgz.
    [ -f "${d}/pcre2-files-before.txt" ] && [ -r "${d}/pcre2-files-before.txt" ] \
        || die "pcre2 guard: ${d}/pcre2-files-before.txt is unreadable — not removing anything; new files: ${d}/replaced.tgz"
    local rc
    for f in "${now[@]}"; do
        rc=0; grep -qxF -- "$f" "${d}/pcre2-files-before.txt" || rc=$?
        case "$rc" in
            0) ;;                                   # was there before: restored above
            1) rm -f -- "$f" || die "pcre2 guard: could not remove the new file $f" ;;
            *) die "pcre2 guard: could not read ${d}/pcre2-files-before.txt — not removing anything; new files: ${d}/replaced.tgz" ;;
        esac
    done
    ldconfig
    lost="$(pcre2_regex_lost "$d")" || die "pcre2 guard: could not re-check regex after the restore"
    [ -z "$lost" ] || die "pcre2 guard: still broken after the restore: ${lost}. Previous files: ${d}/pcre2.tgz, new files: ${d}/replaced.tgz"
    ok "pcre2 guard: previous pcre2 restored — every suPHP build runs regex again (new files saved in ${d}/replaced.tgz)"
}

build_php() {
    local PHPMAJOR="${1:?PHPMAJOR required}"   # 83 / 84 / 85
    local PHPVER="${2:?PHPVER required}"       # 8.4.21

    section "Build PHP ${PHPVER}  (php-fpm${PHPMAJOR})  — atomic-swap deploy"

    local FPMDIR="/opt/alt/php-fpm${PHPMAJOR}"                       # Final live path
    local STAGE_ROOT="/usr/local/src/php-build/stage-${BH_RUN_STAMP}-${PHPMAJOR}"
    local STAGE_FPMDIR="${STAGE_ROOT}${FPMDIR}"                      # Where DESTDIR puts the new install
    local CONFBASE="/usr/local/cwp/.conf/php-fpm_conf"

    [ -f "${CONFBASE}/php${PHPMAJOR}.conf" ] || \
        die "Missing build recipe: ${CONFBASE}/php${PHPMAJOR}.conf  (run deploy-conf first)"

    # ---- Refuse a recipe that links the OS PCRE2 (before anything is touched) ----
    check_external_pcre "${CONFBASE}/php${PHPMAJOR}.conf"

    # ---- Build dependencies (idempotent, safe while live) ----
    install_build_deps

    # ---- Compiler env (build-time only) — branched by EL major ----
    export OPENSSL_CFLAGS="-I/usr/include"
    export OPENSSL_LIBS="-L/usr/lib64"

    if [ "${BH_EL_MAJOR:-8}" -eq 9 ]; then
        log "EL9 build profile: native OpenSSL 3.x, system curl, no PIE flags"
        export PKG_CONFIG_PATH="/usr/lib64/pkgconfig"
        export LDFLAGS="-lssl -lcrypto"
    else
        log "EL8 build profile: isolated curl, PIE flags, OpenSSL 1.1.1k"
        setup_isolated_curl
        export PKG_CONFIG_PATH="/opt/curl-8.7.1/lib/pkgconfig:/usr/lib64/pkgconfig"
        export CPPFLAGS="-I/opt/curl-8.7.1/include -I/usr/include"
        export LDFLAGS="-L/opt/curl-8.7.1/lib -L/usr/lib64 -lssl -lcrypto"
        export CFLAGS="${CFLAGS:-} -fPIE"
        export CXXFLAGS="${CXXFLAGS:-} -fPIE"
        export LDFLAGS="${LDFLAGS} -pie"
    fi

    # ---- CWP pre-conf (pcre2, libavif, ldap, etc.) ----
    if [ -e "${CONFBASE}/php${PHPMAJOR}_pre.conf" ]; then
        local pcre_bk; pcre_bk="$(backup_root)/pcre2-before-php${PHPMAJOR}"
        pcre2_guard_begin "$pcre_bk"
        log "Running php${PHPMAJOR}_pre.conf"
        bash "${CONFBASE}/php${PHPMAJOR}_pre.conf" \
            || warn "php${PHPMAJOR}_pre.conf returned non-zero (non-fatal, continuing)"
        pcre2_guard_end "$pcre_bk" "php${PHPMAJOR}_pre.conf"
    fi

    # ---- Resolve + download PHP source ----
    download_php_source "$PHPVER"

    # ---- Configure with FINAL prefix (path baked into binaries matches post-swap location) ----
    cd "/usr/local/src/php-build/php-${PHPVER}"
    chmod +x "${CONFBASE}/php${PHPMAJOR}.conf" 2>/dev/null || true
    log "Running php${PHPMAJOR}.conf (./configure)  — prefix=${FPMDIR}/usr  (the LIVE path)"
    bash "${CONFBASE}/php${PHPMAJOR}.conf"

    # ---- Compile ----
    BH_JOBS="$(build_jobs)"; BH_NICE="$(build_nice_prefix)"
    log "Compiling PHP ${PHPVER} with -j${BH_JOBS} ${BH_NICE:+(throttled: ${BH_NICE})}"
    log "  (5-15 min — tenants keep serving on the EXISTING PHP during this window)"
    $BH_NICE make -j"$BH_JOBS"

    # ---- Install to STAGING via INSTALL_ROOT (so live install untouched) ----
    # PHP's Makefile uses $(INSTALL_ROOT) for staging installs in install-modules,
    # install-cli, install-build, install-headers, install-fpm etc. Pure DESTDIR
    # is silently ignored by some of those targets in PHP 8.x — files end up at
    # the live path. We pass BOTH variables to cover every PHP version safely.
    log "Staged install -> ${STAGE_FPMDIR}  (INSTALL_ROOT + DESTDIR)"
    rm -rf "$STAGE_ROOT"
    mkdir -p "$STAGE_ROOT"

    # Snapshot live FPMDIR mtime so we can detect accidental writes to live.
    local LIVE_MTIME_BEFORE=""
    [ -d "${FPMDIR}/usr/sbin" ] && LIVE_MTIME_BEFORE=$(stat -c %Y "${FPMDIR}/usr/sbin" 2>/dev/null)

    INSTALL_ROOT="$STAGE_ROOT" DESTDIR="$STAGE_ROOT" make install \
        INSTALL_ROOT="$STAGE_ROOT" DESTDIR="$STAGE_ROOT"

    # Hard safety check: if staging dir is empty AND live dir mtime changed,
    # PHP wrote to live behind our back. Abort loudly before the user thinks
    # nothing happened.
    if [ ! -d "$STAGE_FPMDIR" ]; then
        if [ -n "$LIVE_MTIME_BEFORE" ]; then
            local LIVE_MTIME_AFTER
            LIVE_MTIME_AFTER=$(stat -c %Y "${FPMDIR}/usr/sbin" 2>/dev/null)
            if [ -n "$LIVE_MTIME_AFTER" ] && [ "$LIVE_MTIME_AFTER" != "$LIVE_MTIME_BEFORE" ]; then
                err "PHP make install wrote directly to LIVE ${FPMDIR} despite INSTALL_ROOT/DESTDIR."
                err "Atomic-swap protection failed. The new binaries are already in place at ${FPMDIR}."
                err "Service may be in an inconsistent state. Recommendation:"
                err "  1. Re-run this installer with the same flags (it will now atomic-swap correctly)"
                err "  2. OR manually run external modules:  bash ${CONFBASE}/php${PHPMAJOR}_external.conf"
                err "  3. OR run with BH_SKIP_ATOMIC_SWAP=1 to use the legacy rm-then-build path"
            fi
        fi
        die "INSTALL_ROOT/DESTDIR install did not produce $STAGE_FPMDIR"
    fi
    ok "PHP ${PHPVER} compiled and staged at ${STAGE_FPMDIR}"

    # ---- php.ini + FPM scaffolding INSIDE staging ----
    setup_fpm_scaffolding "$PHPMAJOR" "$FPMDIR" "$STAGE_FPMDIR"

    # ---- Systemd unit (paths reference the FINAL location, OK to install live) ----
    install_systemd_service "$PHPMAJOR" "$FPMDIR"

    # ---- Apache FPM proxy module ----
    install_apache_proxy_module

    # ====================================================================
    # ATOMIC SWAP — only blocking section. Tenants 502 for ~2-5 seconds.
    # ====================================================================
    atomic_swap "$PHPMAJOR" "$FPMDIR" "$STAGE_FPMDIR"

    # ---- Bootstrap CWP's X.Y_last_build.ini ----
    # CWP UI's PHP-FPM Selector reads this to remember "what was last built".
    # On fresh servers admin hasn't clicked Build yet, so the file is missing
    # → UI shows "no previous build" state. Auto-generate it now so the UI
    # behaves correctly for our deployed versions. Re-uses our shipped
    # selector/X.Y.elN.ini, quotes values, appends [version] block.
    local _dot_major; _dot_major="${PHPMAJOR:0:1}.${PHPMAJOR:1}"
    deploy_last_build_ini "$_dot_major" "$PHPVER"

    # ---- External modules (imagick, redis, etc.) — now against the NEW LIVE install ----
    # During this window (~3-5 min), sites using these extensions get errors.
    # Core PHP is alive, but imagick/redis/memcache/ioncube haven't loaded yet.
    if [ -e "${CONFBASE}/php${PHPMAJOR}_external.conf" ]; then
        section "Building external modules (degraded window — imagick/redis/etc. unavailable)"
        log "Sites using these extensions will error for ~3-5 min until each module finishes"
        bash "${CONFBASE}/php${PHPMAJOR}_external.conf" || warn "Some external modules failed (non-fatal)"
        ok "External modules built"
    fi

    # ---- php.d: drop loaders for compiled-in modules, then carry over the old
    #      install's extension .ini files the new build did not recreate ----
    prune_static_extension_inis "$FPMDIR" \
        || warn "static-module loader check failed — check php -m for 'already loaded' warnings"
    carry_over_extension_inis "${FPMDIR}.rollback.${BH_RUN_STAMP}" "$FPMDIR" \
        || warn "extension .ini carry-over failed — compare php.d with ${FPMDIR}.rollback.${BH_RUN_STAMP} by hand"
    log "Restarting php-fpm${PHPMAJOR} to load the extensions"
    systemctl restart "php-fpm${PHPMAJOR}" || warn "php-fpm${PHPMAJOR} did not restart cleanly"

    # ---- Auto-disable noisy extensions (not ones the previous install loaded) ----
    disable_noisy_extensions "$FPMDIR" "${FPMDIR}.rollback.${BH_RUN_STAMP}"

    # ---- Monit integration ----
    integrate_monit "$PHPMAJOR"

    # ---- CSF pignore ----
    update_csf_pignore "$FPMDIR"

    # ---- Final restart so all extension changes take effect ----
    systemctl restart "php-fpm${PHPMAJOR}" || warn "final restart had issues"

    # ---- Cleanup staging (rollback dir kept until the whole run succeeds) ----
    rm -rf "$STAGE_ROOT"
    rm -rf /usr/local/src/php-build /usr/local/src/build-dir
    ok "PHP ${PHPVER} (php-fpm${PHPMAJOR}) build finished"
}

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

# A recipe CWP's GUI generated on EL8 can carry --with-external-pcre, which
# links PHP against the OS PCRE2 (10.32 on EL8, years older than the copy PHP
# bundles). deploy_conf keeps an existing recipe unless --force-conf, so a box
# where someone once clicked Build in the CWP GUI keeps that flag on every
# rebuild without a word. Refuse on EL8 before anything is downloaded or built.
check_external_pcre() {
    local conf="$1"
    grep -q -- '--with-external-pcre' "$conf" 2>/dev/null || return 0
    if [ "${BH_EL_MAJOR:-8}" -eq 9 ]; then
        log "$(basename "$conf") uses --with-external-pcre (expected on EL9: current system PCRE2)"
        return 0
    fi
    warn "!!! ${conf} contains --with-external-pcre"
    warn "!!! PHP would link the EL8 system PCRE2 (10.32) instead of its bundled PCRE2."
    if [ "${BH_ALLOW_EXTERNAL_PCRE:-0}" = "1" ]; then
        warn "!!! BH_ALLOW_EXTERNAL_PCRE=1 — building with the system PCRE2 anyway"
        return 0
    fi
    die "Refusing to build with --with-external-pcre on EL8. Re-run with --force-conf (without --build-only) to replace ${conf} with the repo recipe (the old file is backed up), or set BH_ALLOW_EXTERNAL_PCRE=1 to build with the system PCRE2 anyway."
}

# Remove stale build leftovers (.rollback.*/.failed.*/.bak.*) from /opt/alt.
# These accumulate across builds and BREAK CWP's user-panel PHP Selector — it
# scans /opt/alt/php* and chokes on the non-version directory names (blank
# version dropdown + "Cannot read properties of null (reading 'forEach')").
# Call ONLY at the END of a successful run (install.sh does): until then the
# .rollback dir is the only copy of the old install's php.ini / php.d and is
# read by carry_over_extension_inis after the external modules are built.
#
# .rollback.<stamp> dirs are MOVED (not deleted) to
# /root/cwp-php-backups/<stamp>/rollback/php-fpmNN — out of /opt/alt so the
# Selector works, but still there to restore from or diff against. Each move is
# recorded in BH_ROLLBACK_KEPT for the final summary. .failed/.bak are deleted.
BH_ROLLBACK_KEPT=()
prune_alt_leftovers() {
    local d n=0 stamp dst
    for d in /opt/alt/php*.rollback.*; do
        [ -d "$d" ] || continue
        stamp="${d##*.rollback.}"
        dst="/root/cwp-php-backups/${stamp}/rollback/$(basename "${d%.rollback.*}")"
        if [ -e "$dst" ]; then
            dst="${dst}.$(date +%s)"
        fi
        mkdir -p "$(dirname "$dst")"
        if mv "$d" "$dst"; then
            ok "previous install moved out of /opt/alt: ${d} -> ${dst}"
            BH_ROLLBACK_KEPT+=("$dst")
            n=$((n+1))
        else
            warn "could not move ${d} out of /opt/alt — CWP PHP Selector may show a blank version list until it is moved"
        fi
    done
    for d in /opt/alt/php*.failed.* /opt/alt/php*.bak.*; do
        [ -d "$d" ] || continue
        rm -rf "$d" && n=$((n+1))
    done
    [ "$n" -gt 0 ] && ok "cleared ${n} build-leftover dir(s) from /opt/alt (keeps CWP PHP Selector working)"
    return 0
}

# Keep only the newest N timestamped snapshots in /root/cwp-php-backups. Each run
# stashes the prior /usr/local/ioncube (~90MB) + pool configs there; without
# retention they pile up to GBs across rebuilds. Only touches YYYYMMDD-HHMMSS dirs
# (never stale-libs/ or other named subdirs). The most recent snapshots still cover
# pool-config restore. Default keep=5.
# Whole previous installs (rollback/, ~150-250MB per PHP version) are kept in the
# newest BH_KEEP_ROLLBACKS snapshots only (default 2).
prune_old_backups() {
    local keep="${1:-5}" base="/root/cwp-php-backups"
    local keep_rb="${BH_KEEP_ROLLBACKS:-2}"
    [ -d "$base" ] || return 0
    # if-form, not `a && b`: under set -euo pipefail a false test as the last
    # command of the loop body fails the whole pipeline and ends install.sh.
    ls -1dt "$base"/[0-9]*/ 2>/dev/null | tail -n +$((keep+1)) | while read -r d; do
        if [ -n "$d" ]; then rm -rf "$d"; fi
    done
    ls -1dt "$base"/[0-9]*/ 2>/dev/null | tail -n +$((keep_rb+1)) | while read -r d; do
        if [ -n "$d" ] && [ -d "${d}rollback" ]; then rm -rf "${d}rollback"; fi
    done
    ok "backup retention: kept newest ${keep} snapshot(s) in ${base} (previous installs in the newest ${keep_rb})"
    return 0
}

# Atomic swap: the only blocking section of the build. Stop FPM, move dirs,
# carry over user pool configs, restart FPM. ~2-5 sec downtime. If the new
# install fails to start, auto-roll-back to the previous install.
atomic_swap() {
    local PHPMAJOR="$1" FPMDIR="$2" STAGE_FPMDIR="$3"
    local SVC="php-fpm${PHPMAJOR}"
    local ROLLBACK_DIR="${FPMDIR}.rollback.${BH_RUN_STAMP}"

    section "Atomic swap  — ~2-5 sec downtime window"

    [ -d "$STAGE_FPMDIR" ] || die "Staging dir missing: $STAGE_FPMDIR  (build did not complete)"

    # Stop service so the binaries aren't held by running processes during mv.
    # grep >/dev/null, not grep -q: -q exits at the first match, systemctl then
    # dies of SIGPIPE and pipefail turns the match into "no such unit" (fran01
    # 2026-11-19: the stop was skipped, the old master kept running, the swap
    # rolled back).
    if systemctl list-unit-files 2>/dev/null | grep "${SVC}.service" >/dev/null; then
        log "Stopping ${SVC}"
        systemctl stop "$SVC" 2>/dev/null || true
    fi

    # Move old install aside as rollback; install new in its place.
    if [ -d "$FPMDIR" ]; then
        mv "$FPMDIR" "$ROLLBACK_DIR"
        ok "Old install preserved at ${ROLLBACK_DIR}  (kept until the run ends, then moved to /root/cwp-php-backups/${BH_RUN_STAMP}/rollback/)"
    fi
    mv "$STAGE_FPMDIR" "$FPMDIR"
    ok "Swapped staged install -> ${FPMDIR}"

    # Carry over user pool configs from the rollback dir.
    if [ -d "${ROLLBACK_DIR}/usr/etc/php-fpm.d/users" ] && \
       compgen -G "${ROLLBACK_DIR}/usr/etc/php-fpm.d/users/*.conf" > /dev/null; then
        mkdir -p "${FPMDIR}/usr/etc/php-fpm.d/users"
        cp -a "${ROLLBACK_DIR}/usr/etc/php-fpm.d/users/." "${FPMDIR}/usr/etc/php-fpm.d/users/"
        ok "Carried over $(ls "${FPMDIR}/usr/etc/php-fpm.d/users/"*.conf 2>/dev/null | wc -l) user pool configs"
    elif [ -z "$(ls -A /root/cwp-php-backups/*/php-fpm${PHPMAJOR}-users/*.conf 2>/dev/null | head -1)" ]; then
        log "No user pool configs to restore (fresh install)"
    else
        # No pools in rollback dir but a prior backup exists — fall back
        local prior
        prior=$(ls -1dt /root/cwp-php-backups/*/php-fpm${PHPMAJOR}-users 2>/dev/null \
                | while read -r d; do
                      compgen -G "${d}/*.conf" >/dev/null && echo "$d" && break
                  done | head -1)
        if [ -n "$prior" ]; then
            mkdir -p "${FPMDIR}/usr/etc/php-fpm.d/users"
            cp -a "${prior}/." "${FPMDIR}/usr/etc/php-fpm.d/users/"
            ok "Carried over pools from prior backup: $prior"
        fi
    fi

    # Carry over CUSTOM top-level pools (php-fpm.d/*.conf).
    #
    # Only users/*.conf was preserved above, so any pool written directly into
    # php-fpm.d/ was destroyed by the tree swap. Real breakage on 2026-08-02:
    # rc-upgrade-cwp gives Roundcube its own php-fpm83 pool
    # (php-fpm.d/roundcube.conf -> /run/rc-php83.sock); rebuilding 8.3 removed it,
    # the socket never came back, and webmail served 502 Bad Gateway on every box
    # whose 8.3 we rebuilt. Nothing in the build output hinted at it.
    #
    # Skip the three files _write_fpm_scaffold regenerates; everything else in
    # that directory was put there deliberately by an admin or another tool and
    # must survive a point-release rebuild.
    local rb_d="${ROLLBACK_DIR}/usr/etc/php-fpm.d"
    if [ -d "$rb_d" ]; then
        local carried=0 pc
        for pc in "$rb_d"/*.conf; do
            [ -f "$pc" ] || continue
            case "$(basename "$pc")" in
                cwpsvc.conf|users.conf|www.conf.default) continue ;;
            esac
            cp -a "$pc" "${FPMDIR}/usr/etc/php-fpm.d/" 2>/dev/null && carried=$((carried + 1))
        done
        if [ "$carried" -gt 0 ]; then
            ok "Carried over ${carried} custom pool config(s) (e.g. roundcube.conf)"
        fi
    fi

    # Carry over php.ini values + settings-only php.d/*.ini (disable_functions,
    # opcache sizing, CVE mitigations, big-upload limits) — the new tree has a
    # STOCK php.ini and an EMPTY php.d. Must happen before the first start.
    if [ -d "$ROLLBACK_DIR" ]; then
        # `|| warn`: FPM is stopped right now — a carry-over hiccup must never
        # abort the run (set -e) before the start/rollback below.
        carry_over_php_ini "${ROLLBACK_DIR}/usr/php/php.ini" "${FPMDIR}/usr/php/php.ini" \
            || warn "php.ini carry-over failed — compare with ${ROLLBACK_DIR}/usr/php/php.ini by hand"
        carry_over_settings_inis "${ROLLBACK_DIR}/usr/php/php.d" "${FPMDIR}/usr/php/php.d" \
            || warn "php.d carry-over failed — compare with ${ROLLBACK_DIR}/usr/php/php.d by hand"
    fi

    # Reload systemd in case the unit file just got installed/updated.
    systemctl daemon-reload

    # Start new service.
    log "Starting ${SVC}"
    # `|| true`: under install.sh's set -e a failed start would otherwise exit
    # right here and never reach the rollback below.
    systemctl start "$SVC" 2>/dev/null || true

    # Give it a moment, then verify.
    sleep 2
    if systemctl is-active --quiet "$SVC"; then
        ok "${SVC} active  — atomic swap complete"
        # The .rollback dir stays until install.sh finishes (prune_alt_leftovers):
        # carry_over_extension_inis still reads it after the external modules.
        return 0
    fi

    # FAILURE PATH — rollback.
    err "${SVC} failed to start with new install. Rolling back."
    systemctl stop "$SVC" 2>/dev/null || true
    if [ -d "$ROLLBACK_DIR" ]; then
        mv "$FPMDIR" "${FPMDIR}.failed.${BH_RUN_STAMP}"
        mv "$ROLLBACK_DIR" "$FPMDIR"
        systemctl daemon-reload
        systemctl start "$SVC" || true
        if systemctl is-active --quiet "$SVC"; then
            ok "Rolled back to previous install. Service restored. New (failed) build at ${FPMDIR}.failed.${BH_RUN_STAMP}"
        else
            err "Rollback restart ALSO failed. Manual intervention needed: check journalctl -u ${SVC}"
        fi
    else
        err "No rollback dir to restore from. Was this a fresh install?"
    fi
    die "atomic_swap failed — see logs above"
}

install_build_deps() {
    local pkgs=(
        krb5-devel glibc-common gnutls-devel
        libargon2 libargon2-devel libbsd-devel
        perl libzip libzip-devel pcre2 pcre2-devel
        libavif libavif-devel uw-imap-devel openssl-devel
        libjpeg-turbo libjpeg-turbo-devel libpng-devel
        libwebp-devel freetype-devel libxml2-devel
        sqlite-devel oniguruma oniguruma-devel
        libnghttp2-devel zlib-devel
        ImageMagick ImageMagick-devel
        libevent libevent-devel cyrus-sasl-devel
        libmemcached libmemcached-devel
    )
    log "Installing build dependencies (${#pkgs[@]} packages)"
    local pkg
    for pkg in "${pkgs[@]}"; do
        dnf -y install "$pkg" >/dev/null 2>&1 \
            || warn "skip: $pkg (not available)"
    done
    ok "build deps done"
}

setup_isolated_curl() {
    local CURL_VER="8.7.1"
    local CURL_PREFIX="/opt/curl-${CURL_VER}"

    if [ -x "${CURL_PREFIX}/bin/curl" ]; then
        ok "Isolated curl ${CURL_VER} already present at ${CURL_PREFIX}"
        return 0
    fi

    log "Building isolated curl ${CURL_VER} -> ${CURL_PREFIX}  (PHP build-time only)"
    set +e
    (
        cd /usr/local/src || exit 1
        rm -rf "curl-${CURL_VER}" "curl-${CURL_VER}.tar.gz"
        if ! wget -q "https://curl.se/download/curl-${CURL_VER}.tar.gz" \
                  -O "curl-${CURL_VER}.tar.gz"; then
            echo "FAIL_WGET"; exit 2
        fi
        tar -xzf "curl-${CURL_VER}.tar.gz" && cd "curl-${CURL_VER}" || exit 2
        # Note: don't pass --disable-shared=no (bogus). Just request what we need.
        # --without-libpsl: EL8 may lack libpsl-devel; curl doesn't strictly need it.
        ./configure --prefix="${CURL_PREFIX}" \
            --with-openssl \
            --with-nghttp2 \
            --with-zlib \
            --without-libpsl \
            --enable-shared \
            --enable-static
        if [ $? -ne 0 ]; then echo "FAIL_CONFIGURE"; exit 2; fi
        $(build_nice_prefix) make -j"$(build_jobs)"
        if [ $? -ne 0 ]; then echo "FAIL_MAKE"; exit 2; fi
        make install
    )
    local rc=$?
    set -e

    if [ $rc -ne 0 ] || [ ! -x "${CURL_PREFIX}/bin/curl" ]; then
        warn "Isolated curl build failed — PHP will use system libcurl. Some features may be limited."
        return 0
    fi

    # NB: deliberately NOT writing to /etc/ld.so.conf.d — that's the dnf-breaking trap
    ok "Isolated curl ${CURL_VER} ready at ${CURL_PREFIX}"
}

download_php_source() {
    local PHPVER="$1"
    local CWP_URL="http://static.cdn-cwp.com/files/php/php-${PHPVER}.tar.gz"
    local PHPNET_URL="https://www.php.net/distributions/php-${PHPVER}.tar.gz"
    local GITHUB_URL="https://codeload.github.com/php/php-src/tar.gz/refs/tags/php-${PHPVER}"

    local PHPSOURCE=""
    local url
    for url in "$CWP_URL" "$PHPNET_URL" "$GITHUB_URL"; do
        log "Trying source: $url"
        local tmp="/tmp/php-test-${PHPVER}.tar.gz"
        rm -f "$tmp"
        if curl -L -fsS --max-time 30 -o "$tmp" "$url" 2>/dev/null && \
           file "$tmp" | grep -qiE "gzip compressed data|tar archive"; then
            PHPSOURCE="$url"
            rm -f "$tmp"
            break
        fi
        rm -f "$tmp"
    done

    [ -n "$PHPSOURCE" ] || die "Could not download a valid PHP source for ${PHPVER}"
    ok "Using PHP source: $PHPSOURCE"

    rm -rf /usr/local/src/php-build
    mkdir -p /usr/local/src/php-build
    cd /usr/local/src/php-build
    wget -q "$PHPSOURCE" -O "php-${PHPVER}.tar.gz"
    tar -xzf "php-${PHPVER}.tar.gz"
    [ -d "php-${PHPVER}" ] || die "PHP source did not extract as php-${PHPVER}/"
}

setup_fpm_scaffolding() {
    # FPMDIR = path that gets baked INTO the config content (the final live path
    # after atomic swap). TARGET = where the files actually get written to right
    # now (the staging dir during build; or = FPMDIR for the old in-place flow).
    local PHPMAJOR="$1" FPMDIR="$2" TARGET="${3:-$2}"

    mkdir -p "${TARGET}/usr/php/php.d" \
             "${TARGET}/usr/var/sockets" \
             "${TARGET}/usr/etc/php-fpm.d" \
             "${TARGET}/usr/etc/php-fpm.d/users"

    rsync php.ini-production "${TARGET}/usr/php/php.ini"

    sed -i 's/^short_open_tag.*/short_open_tag = On/'                            "${TARGET}/usr/php/php.ini"
    sed -i 's/^;cgi.fix_pathinfo=.*/cgi.fix_pathinfo=1/'                         "${TARGET}/usr/php/php.ini"
    sed -i 's/.*mail.add_x_header.*/mail.add_x_header = On/'                    "${TARGET}/usr/php/php.ini"
    sed -i 's@.*mail.log.*@mail.log = /usr/local/apache/logs/phpmail.log@'      "${TARGET}/usr/php/php.ini"

    # File CONTENT references FPMDIR (the final live path after swap),
    # files themselves are WRITTEN to TARGET (staging during atomic-swap build).
    echo "include=${FPMDIR}/usr/etc/php-fpm.d/users/*.conf" > "${TARGET}/usr/etc/php-fpm.d/users.conf"
    echo "include=${FPMDIR}/usr/etc/php-fpm.d/*.conf"      > "${TARGET}/usr/etc/php-fpm.conf"

    cat > "${TARGET}/usr/etc/php-fpm.d/cwpsvc.conf" <<EOF
[cwpsvc]
listen = ${FPMDIR}/usr/var/sockets/cwpsvc.sock
listen.owner = cwpsvc
listen.group = cwpsvc
listen.mode = 0640
user = cwpsvc
group = cwpsvc
pm = ondemand
pm.max_children = 25
pm.process_idle_timeout = 15s
request_terminate_timeout = 0
EOF

    ok "FPM scaffolding written to ${TARGET}  (content paths -> ${FPMDIR})"
}

install_systemd_service() {
    local PHPMAJOR="$1" FPMDIR="$2"
    if [ -f sapi/fpm/php-fpm.service ]; then
        cp sapi/fpm/php-fpm.service "/usr/lib/systemd/system/php-fpm${PHPMAJOR}.service"
        sed -i "s|\${exec_prefix}|${FPMDIR}/usr|g" "/usr/lib/systemd/system/php-fpm${PHPMAJOR}.service"
        sed -i "s|\${prefix}|${FPMDIR}/usr|g"      "/usr/lib/systemd/system/php-fpm${PHPMAJOR}.service"
        systemctl daemon-reload
        systemctl enable "php-fpm${PHPMAJOR}" >/dev/null 2>&1
        ok "systemd unit php-fpm${PHPMAJOR}.service installed"
    else
        warn "sapi/fpm/php-fpm.service missing — service not installed"
    fi
}

# Rename listed extensions' .ini -> .ini.disabled so PHP won't load them.
# Default list (BH_DISABLE_EXTENSIONS): mongodb, sourceguardian.
#  - mongodb: bundled mongodb-1.17/1.18 emits PHP 8.3+ deprecation warnings about
#    missing string return type on __toString() interfaces.
#  - sourceguardian: the SG loader installed by the bundled script doesn't always
#    match the PHP point release's Zend API; produces noisy "requires Zend API
#    420220829, you have 420230831" warnings on every CLI invocation.
# .so files stay on disk — flip the .disabled suffix back to enable.
# An extension the previous install had ENABLED (<rollback>/usr/php/php.d/<ext>.ini) is
# left enabled: a rebuild must not switch off something sites were already using.
disable_noisy_extensions() {
    local FPMDIR="$1" OLDDIR="${2:-}"
    local inidir="${FPMDIR}/usr/php/php.d"
    [ -d "$inidir" ] || return 0

    local list="${BH_DISABLE_EXTENSIONS:-mongodb,sourceguardian}"
    [ -z "$list" ] && return 0

    log "Auto-disabling noisy extensions: $list  (override with BH_DISABLE_EXTENSIONS=)"
    local ext
    IFS=',' read -r -a exts <<< "$list"
    for ext in "${exts[@]}"; do
        ext="$(echo "$ext" | xargs)"          # trim
        [ -z "$ext" ] && continue
        local ini="${inidir}/${ext}.ini"
        if [ -n "$OLDDIR" ] && [ -f "${OLDDIR}/usr/php/php.d/${ext}.ini" ]; then
            [ -f "$ini" ] && ok "Kept ${ext}.ini enabled — the previous install loaded it"
            continue
        fi
        if [ -f "$ini" ]; then
            mv "$ini" "${ini}.disabled"
            ok "Disabled ${ext}.ini -> ${ext}.ini.disabled  (rename back to re-enable)"
        fi
    done
}

install_apache_proxy_module() {
    if [ ! -e "/usr/local/apache/conf.d/php-fpm.conf" ] && [ -d /usr/local/apache/conf.d ]; then
        cat > /usr/local/apache/conf.d/php-fpm.conf <<'EOF'
<IfModule !proxy_fcgi_module>
    LoadModule proxy_fcgi_module modules/mod_proxy_fcgi.so
</IfModule>
EOF
        ok "Apache mod_proxy_fcgi loader installed"
    fi
}

integrate_monit() {
    local PHPMAJOR="$1"
    if [ -d /etc/monit.d ] && [ ! -e "/etc/monit.d/php-fpm${PHPMAJOR}" ] && \
       [ -e "/usr/local/cwpsrv/htdocs/resources/conf/monit.d/php-fpm${PHPMAJOR}" ]; then
        cp "/usr/local/cwpsrv/htdocs/resources/conf/monit.d/php-fpm${PHPMAJOR}" /etc/monit.d/ 2>/dev/null \
            && monit reload 2>/dev/null \
            && ok "monit: php-fpm${PHPMAJOR} integrated"
    fi
}

update_csf_pignore() {
    local FPMDIR="$1"
    if ! command -v csf >/dev/null 2>&1; then return 0; fi
    if csf -v 2>&1 | grep -qi disabled; then
        log "CSF disabled — skipping pignore update"
        return 0
    fi
    [ -e /etc/csf/csf.pignore ] || return 0

    local entry
    for entry in \
        "exe:${FPMDIR}/usr/sbin/php-fpm" \
        "exe:${FPMDIR}/usr/bin/php"
    do
        grep -qF "$entry" /etc/csf/csf.pignore || echo "$entry" >> /etc/csf/csf.pignore
    done

    if command -v memcached >/dev/null 2>&1; then
        grep -qF "exe:/usr/bin/memcached" /etc/csf/csf.pignore \
            || echo "exe:/usr/bin/memcached" >> /etc/csf/csf.pignore
    fi
    if command -v redis-server >/dev/null 2>&1; then
        grep -qF "exe:/usr/bin/redis-server" /etc/csf/csf.pignore \
            || echo "exe:/usr/bin/redis-server" >> /etc/csf/csf.pignore
    fi

    csf -r >/dev/null 2>&1 && ok "CSF pignore updated and reloaded"
}
