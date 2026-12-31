{
  description = "Monty's NixOS flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Pinned to last known-good nixos-25.11 rev for elegoo-slicer AppImage compatibility
    # (glib 2.86 broke wx's g_dbus_proxy_call_sync; this rev has the last working glib)
    nixpkgs-elegoo-compat.url = "github:NixOS/nixpkgs/10e7ad5bbcb421fe07e3a4ad53a634b0cd57ffac";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The monitored tmux session is maintained in its own repository and this
    # host configures it instead of reimplementing it, so a fix lands once and
    # both the published module and this host get it. Pinned by rev; bump it the
    # same way as any other input.
    #
    # This revision `b7dade8bbc9c9aea51459dc3636886dd22282536` is 2 commits after
    # the previous pin `35a77a587eadd169eb75a4774a0e1411396e90dd` (revCount 69 to
    # 71): the packaged stamp filter is built with a store-path interpreter
    # rather than "#!/usr/bin/env python3", and a watchdog pass retires a pipe
    # flag that no live filter is behind.
    tmux-share = {
      url = "git+https://git.montycasa.net/patrick/tmux-share?rev=b7dade8bbc9c9aea51459dc3636886dd22282536";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-flatpak = {
      url = "github:gmodena/nix-flatpak";
    };

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # Pinned to NookBridge main at e75e3c0. The range carries #381 and #383.
    #
    # #381: a successful create, append or update whose produced stored row
    # exceeds 12,533,744 bytes still succeeds and additionally carries
    # `syncWarning: "may_exceed_sync_limit"` (and the MCP tools add
    # `syncWarningMessage`; `nookctl` prints the caveat). Nothing is refused,
    # truncated or delayed for size, and results at or below the limit omit
    # the field. The limit applies to the note as stored (HTML with block
    # IDs), not its text, so for ordinary paragraphs it starts at about
    # 8 MiB of Markdown. The figure comes from the open-source sync server
    # and is unverified for the hosted service.
    #
    # #383: the vendored `@notesnook/core` 8.1.3 is patched so that a push
    # the server does not accept fails the sync instead of being marked
    # synced, leaving the rows unsynced and the pending markers kept for a
    # later retry; batches already accepted stay synced. `npm run build`
    # applies and verifies the patch before `tsc`, so
    # `packages/nookbridge.nix` needs no edit, and the build fails closed if
    # the patch is missing, does not apply or the installed core version
    # changes. This is defensive: that answer is not known to be reachable
    # in the open-source server, whose `Commit()` returns true or throws.
    #
    # No option, unit, Hermes setting, service-config schema, read policy or
    # socket change; on-disk state: none. `package.json` changes only its
    # `build` and `postinstall` scripts (the dependency list is unchanged),
    # `package-lock.json` is unchanged, so `npmDepsHash` is unchanged and
    # `packages/nookbridge.nix` needs no edit; the bin map is unchanged and
    # no new bin or entry file appears.
    #
    # Earlier pin ce55fed:
    # Pinned to NookBridge main at ce55fed. The change is #377, which
    # implements the ruling that NookBridge imposes no note-size limit
    # stricter than Notesnook's own, and the vendored Notesnook client has
    # none.
    #
    # Reads: the stored-row gate and the decoder's shape guards are gone; a
    # note the structured decoder cannot take goes to a streaming read-only
    # fallback (linear, iterative, bounded by depth plus output), and read
    # deadlines scale with the note's size.
    #
    # Writes: the MCP, stored-content, fragment and admission size caps are
    # gone; content larger than one RPC frame uses the protocol-2
    # request-body path, write and connection deadlines scale with the bytes
    # carried, and a title is bounded only by the 64 KiB frame that carries
    # it.
    #
    # What stays: 64 KiB single-frame framing; the operator surface stays
    # single-frame at 64 KiB (its view still refuses stored rows over
    # 262,144 bytes before the inline decode); `nook-mcp` paging; and the
    # 256 MiB transport and body buffers (the MCP stdio buffer is 256 MiB
    # and the MCP note cache is 256 MiB + 8 MiB).
    #
    # Known limits: large edits block nookd's main thread while they run
    # (measured about 9 s at 8 MiB and about 40 s at 32 MiB); a 32 MiB edit
    # peaks at about 3.3 GiB under MemoryMax=4G; a 128 MiB escape-dense note
    # exceeds the 256 MiB body bound; and Notesnook's open-source sync server
    # caps an item's cipher at 16,711,680 characters, about 12,533,744 bytes
    # per stored row (P). Whether the hosted service uses that value is
    # unverified, and NookBridge no longer guards writes against it, so a
    # larger note may save locally but fail to sync.
    #
    # No option, unit, Hermes setting, service-config schema, read policy or
    # socket change; on-disk state: none. `package.json` and
    # `package-lock.json` are unchanged across the two pins, so
    # `npmDepsHash` is unchanged and `packages/nookbridge.nix` needs no
    # edit; the bin map is unchanged and no new bin or entry file appears.
    #
    # Earlier pin 782f54c:
    # Pinned to NookBridge main at 782f54c. The change felt is #376: it
    # completes the #372/#374 paging fix. Since #372, the metadata-only
    # per-page check answered `service_unavailable` in production because
    # the daemon's MCP-socket runtime was never given the lock reader (only
    # the operator socket was), so no note over 64 KiB could be read or
    # edited through Hermes. nookd now forwards it. A new test boots the
    # daemon through its production startup path over the real core.
    #
    # No option, unit, Hermes setting, schema, read policy or socket change.
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit; the bin map is unchanged. The VM test was not rerun:
    # this change touches no startup locking or packaging.
    #
    # Earlier pin b7d8457:
    # Pinned to NookBridge main at b7d8457. The change an operator and
    # Hermes will feel is #374: it fixes the #372 regression in which every
    # `notesnook_get_note` of a note whose Markdown is over 64 KiB answered
    # `service_unavailable` (edits to such notes failed too, since they need
    # a read first), because `nook-mcp`'s decoder rejected the daemon's
    # `contentStatus: "metadata"` per-page check answer. The decoder now
    # accepts it only in the exact no-content shape; content reads fail
    # closed if one ever reaches them. A new end-to-end test drives the real
    # daemon and the real MCP server.
    #
    # No option, unit, Hermes setting, schema, read policy or socket change.
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit; the bin map is unchanged and no new bin or entry file
    # appears.
    #
    # Earlier pin badcaa5:
    # Pinned to NookBridge main at badcaa5. The range carries #372 and #373.
    #
    # What an operator and Hermes will feel from #372: a note whose Markdown
    # is over 64 KiB now reaches the model as an outline plus pages of at
    # most 32 KiB, through new optional `notesnook_get_note` fields (`page`,
    # `section`, `integrityToken`, `handle`). A note at or under 64 KiB is
    # returned byte for byte as before. A large note's first read can answer
    # `preparing` with a handle to poll: the probe answers `oversize` and the
    # fetch continues in the background. `nook-mcp` keeps a memory-only cache
    # (64 MiB, 8 notes, a 10 min idle TTL, a 60 min absolute TTL, never on
    # disk). Before every cached page it makes a metadata-only `notes.get`
    # check (`metadataOnly: true`, a new optional daemon flag): it reads no
    # note content for a note that names its content row; for the rare note
    # with no contentId, the lock rule uses the same by-note lookup as before
    # #373, as main did. That check is what stops the next page after a lock,
    # deny or delete. The MCP stdio buffer rises to 32 MiB.
    #
    # From #373: negotiated reads rise from 1 MiB to 4 MiB, measured on the
    # row as Notesnook syncs it. Reads and write pre-reads no longer trigger
    # core's block-id rewrite for notes that name a content row. A note span
    # that kills the projection worker is fingerprinted (an in-memory
    # SHA-256, at most 1,024 entries, 24 h) and refused on repeat, so one bad
    # note cannot trip the breaker for every read. Plain-div and table spans
    # over 2 MiB, and lists over 150,000 items, are refused up front.
    #
    # Known limits at 4 MiB: notes made of very many tiny blocks, or deeply
    # nested, exceed the 30 s read deadline and answer `unavailable`.
    #
    # Writes and admission: the write bounds and admission are unchanged;
    # write pre-reads now read raw first, so an over-bound row is refused in
    # milliseconds without the rewrite; and one refusal code changed: a 4 MiB
    # tiny-type append answers `unsupported_content` where it was
    # `sync_failed`.
    #
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit; the bin map is unchanged and no new bin or entry file
    # appears. There is no option, unit or Hermes setting change, no
    # method-set removal, and the service-configuration schema, read-policy
    # allowlists and socket permissions are unchanged.
    #
    # Earlier pin 3c1769a:
    # Pinned to NookBridge main at 3c1769a. The change an operator will
    # feel is #371 (fixes #370): nookd now reclaims a stale
    # single-instance lock left by an unclean stop (SIGKILL, OOM or a
    # container/host stop), instead of exiting 78 forever. The lock
    # records the kernel boot ID and process start time, and a start is
    # refused only while that exact process is alive in this boot.
    #
    # Legacy, empty, corrupt and reclaim-gate leftovers follow one
    # staleness rule (pre-boot, predating the holder by more than 2 s,
    # or older than 5 s), and every error leans toward refusing.
    # SIGTERM shutdown is bounded at ~10 s (≤ ~11 s worst case), under
    # the unit's 15 s TimeoutStopSec, so a normal stop always releases
    # the lock.
    #
    # On-disk: the lock file format changes to v2 JSON. Rollback note: a
    # pre-#371 build refuses ANY existing lock file, so roll back only
    # after a clean stop, or remove the lock by hand.
    #
    # `package.json`'s only change is a new test script, so dependencies
    # and `package-lock.json` are unchanged, `npmDepsHash` is unchanged
    # and `packages/nookbridge.nix` needs no edit; the bin map is
    # unchanged. There is no option, unit or Hermes setting change, and
    # the service-configuration schema, read-policy allowlists and
    # socket permissions are unchanged.
    #
    # Earlier pin 0f194a4: The range carries #368 and
    # #369. What an operator will feel today: nothing. The 262,144-byte
    # write bound still binds first, so no write outcome changes.
    #
    # What's new: every forward bridge write that produces a new row is
    # now also checked against Notesnook's sync admission bound
    # (P ≤ 12,529,648 bytes: the 12,533,744-byte row ceiling less a
    # 4 KiB guard, as Notesnook stringifies the row), and the sync
    # queue's pending rows are budgeted at 64 MiB so that a push batch
    # can never exceed the server's 100 MiB message limit. A write past
    # the budget is refused with `sync_required` until the next sync.
    # At today's 262,144-byte data bound, no row a bridge write can
    # produce comes near the budget: 64 pending rows stay far below
    # 64 MiB. The legacy charge is 262,144 bytes per marker that has
    # no recorded size.
    #
    # On-disk state: a new sidecar KV record holds per-row sizes. The
    # main sync-queue record is byte-identical to before, so booting an
    # earlier generation loads the queue intact; this was verified
    # against 35e5730. A missing or corrupt sidecar falls back and
    # never blocks startup.
    #
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit. There is no option, unit or Hermes setting change,
    # and the method set, service-configuration schema, read-policy
    # allowlists and socket permissions are unchanged.
    #
    # Earlier pin 35e5730: The change an operator will
    # feel is #367 (fixes #366): every forward bridge write path now emits
    # Notesnook's own `data-block-id` attributes, so core's preProcess no
    # longer rewrites and persists bridge-written notes when they are read
    # or listed. Notes the bridge wrote before this pin are still rewritten
    # once by core on their next read (≤0.13 s at the 262,144-byte bound).
    #
    # No bound value changes, but the effective text capacity under the
    # 262,144-byte write bound shrinks to about 218–221 KB for flat prose,
    # about 68–70 KB for many-tiny-paragraph notes (id-less-equivalent
    # text). Read-back Markdown is unchanged.
    #
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit; no new bin or entry file. There is no option, unit or
    # Hermes setting change, and the method set, service-configuration
    # schema, read-policy allowlists, socket permissions and on-disk
    # state are untouched; there is no migration.
    #
    # Earlier pin 24c47df: The change a reader feels is
    # #362: a `notes.get` / `notesnook_get_note` call that negotiates a
    # response body may now return a stored row up to 1 MiB (was 256 KiB).
    # `nook-mcp`, which Hermes uses, negotiates automatically. Projection
    # runs span by span in the worker under a 30 s read deadline; the daemon
    # grants such a request max(configured, 42 s) capped at the 60 s schema
    # maximum, and the MCP proxy extends its per-call deadline to 44 s from
    # the start of the call, only at the accept exchange, never shortening a
    # longer custom deadline. Every other request keeps 10 s in the daemon
    # and 12 s in the proxy, so Hermes's 60 s MCP timeout still covers it
    # and no unit, option or Hermes setting changes.
    #
    # A `notes.get` that does not negotiate a body now answers `oversize`
    # from the row size alone above 262,144 bytes, with zero projection —
    # that is the answer `nook-mcp` retries with `accept` on; before, it
    # answered `unavailable` and the retry never happened. Rows over
    # 1 MiB keep `unavailable`.
    #
    # Caps that moved with the bound, all staging values that #337 replaces
    # with Notesnook's own limit: stored-read bound 1 MiB; decode bound and
    # per-block/inline caps 2 MiB; structural counts 262,144; native parser
    # tokens 2,000,000; fallback tokens 1,000,000; nesting depth 16 → 64
    # (a staging value for #337).
    #
    # #361 (the other merge in this range): a negotiated large read is now
    # projected chunk by chunk in the worker instead of as one
    # whole-document worker job, and the whole-job fallback after a
    # chunked strict refusal runs under a per-call job timeout equal to
    # the remaining request budget, while scan and span jobs keep the
    # global 8 s.
    #
    # Writes and admission bounds are unchanged: a content update to a
    # stored row above 262,144 bytes is refused before any decode, with
    # exactly the code the previous build gave per branch (legacy,
    # exact-header/headerless versioned `too_large`, regex-only frontmatter
    # `unsupported_content`, whitespace-only rows, native-verbatim). A note
    # readable at 1 MiB still cannot be edited through NookBridge. Above
    # 32,768 characters a worker miss answers `unavailable` instead of
    # decoding inline; the edit census skips its inline comparison above
    # 262,144 bytes; operator view and edit preimage keep the 256 KiB bound.
    #
    # Known limit: a ~1 MiB note that is a single top-level block (one
    # giant blockquote) folds as one span and can exceed the 8 s per-job
    # budget, answering `unavailable`. This is documented in the project's
    # docs/usage.md.
    #
    # Follow-up: `nookctl` and the operator socket cannot fetch notes over
    # 256 KiB; there is no response-body path on that socket.
    #
    # Packaging: `package.json` and `package-lock.json` are unchanged across
    # a7e260f..24c47df and the bin map is identical, so `npmDepsHash` in
    # `packages/nookbridge.nix` needs no edit; no new bin or entry file.
    # No service.json, settings, readPolicy, socket-permission, state or
    # migration change.
    #
    # Earlier pin a7e260f: The change an operator will feel
    # is #360: credential-free `nn://` note links now read back as Markdown
    # links, `[text](nn://…)`. Before, the native decoder refused the whole
    # note as `url_inert`, the read fell back to the read-only renderer, and
    # that renderer dropped the target and kept only the text. Such a link
    # can be written only through the versioned note-document Markdown
    # format. Still refused: legacy flat-Markdown links, images,
    # credentialed `nn://` links, other schemes, and `nn://` as an `src`.
    # A corpus note that already holds an `nn://` link therefore switches
    # from `serializer_fallback` to a strict read (`strict`, or
    # `strict_with_preserved_blocks` when the note also has preserved
    # blocks), where the `nn://` link was the note's only native refusal;
    # a note that also holds another `url_inert` link (`tel:`, `#fragment`,
    # or a relative link) stays `serializer_fallback`. Its read-back
    # Markdown changes: the link target now appears where only the link
    # text did before. An edit built from a read taken before the switch,
    # of a note that holds an `nn://` link, was text-only. Submitted after
    # the switch, such a stale body is accepted on the versioned and legacy
    # paths and the stored `nn://` target is silently dropped (the link
    # text remains). This is new with #360: before the switch such
    # submissions were refused or kept the stored content unchanged.
    # `expectedRevision` does not catch it, because the revision token
    # (id + dateEdited) does not change across a deploy and `notes.update`
    # carries no content hash. The reference check binds opaque tokens,
    # not link marks. Re-read a note after the switch before editing it.
    #
    # `package.json` and `package-lock.json` are unchanged across the two
    # pins, so `npmDepsHash` is unchanged and `packages/nookbridge.nix`
    # needs no edit, and the range adds no new bin or entry file the
    # package or checks name. The method set, the service-configuration
    # schema, the read-policy allowlists, the socket permissions and the
    # on-disk state are untouched; there is no migration.
    #
    # Earlier pin b336962: The change an operator will feel is
    # #359: the projection worker now runs with its own V8 heap limits — 256 MiB
    # old generation, 32 MiB young generation and an 8 MiB stack — passed as
    # `resourceLimits` when `nookd` creates it. Without them the worker inherited
    # Node's ~4 GiB old-space default, larger than the service's own cgroup, so a
    # runaway decode grew until the kernel OOM-killed the whole daemon. With them
    # an over-large decode dies alone: the exit is recorded as the closed
    # `projection.worker.exit` record with reason `heap`, the existing breaker
    # counts it (three deaths inside a minute answer `unavailable` for thirty
    # seconds), and `nookd` survives and keeps serving every other request. A
    # read that offered a body and was routed to the dead worker answers
    # `unavailable`; a read that made no offer still projects inline with a
    # byte-identical result. These are staging values that #337/C6 re-measures.
    # `modules/nookbridge.nix` keeps `MemoryMax = "4G"` on the unit; that ceiling
    # is unchanged.
    #
    # The other behaviour change is #352: the decoder's readable-text retry is
    # now per top-level block rather than per document. When a note validates
    # only after readable `text` is dropped, only the blocks whose own byte cap
    # the text reached are re-folded without it; every other block keeps the text
    # it minted and the opaque-token ordinals do not move, so the read decode and
    # the write decode still agree. A validation that still fails a document-wide
    # bound falls back to the previous whole-document retry until C6 removes
    # those bounds. For a note whose retry outcome changes, an edit preimage
    # minted by the previous decoder fails closed
    # (`context_references_mismatch`) until the note is re-read. The census
    # behind owner decision 6 found no such note in 190: compared 187, equal 182,
    # different 0, `retried` 0, failed-after-scan 5 (refused-both 5),
    # scan-refused 3, so no note observed so far changes its Markdown.
    #
    # Four additions have no production caller; #354 and #356 also refactor
    # existing production code byte-identically. #354 adds a fallback span
    # scanner (`note-html-readonly-spans.ts`) and moves the fallback renderer's
    # walk into one shared tokenizer loop; only tests import the scanner, and
    # the review found the walk byte-identical. #356 adds a span-by-span fold
    # (`decodeNoteDocumentNativeBySpan`) that only tests reach — the worker's
    # chunked path uses the scan/fold pair — and makes the existing fold track
    # the minted ordinal separately, which is byte-identical and is what the
    # per-block retry reads.
    # #357 adds a worker job protocol — `projectChunked`, scan and span jobs
    # carrying only their own bytes — with no production caller, and `project` is
    # byte-identical. #358 gives a chunked read its own deadline without counting
    # it as a worker death; still no production caller. #353 names the service
    # and state groups the installer actually sets (docs only), and #355 has
    # `scripts/install-systemd.sh` create the state directory `0700` and the
    # runtime directory `0750`, the modes the unit declares; nix-config runs the
    # NixOS module rather than that installer, so it changes nothing here.
    #
    # `package.json` and `package-lock.json` are unchanged across the two pins,
    # so `npmDepsHash` is unchanged and `packages/nookbridge.nix` needs no edit,
    # and the range adds no new bin or entry file the package or checks name.
    # The method set, the service-configuration schema, the read-policy
    # allowlists, the socket permissions and the on-disk state are untouched;
    # there is no migration.
    #
    # Earlier pin 0e1d9f5: The operator census
    # (`nookctl notes edit-census`) now also compares the chunked document
    # decode against the whole one and prints the result as `chunked-*` lines —
    # `span-tokens`, `compared`, `equal`, `different`, `whole-refused`,
    # `failed-after-scan`, `refused-both`, `retried`, `scan-refused` and
    # `not-compared` — and it takes `--span-tokens <1..30000>` (default 128) to
    # set the span budget that comparison parses with (#351). The counts are
    # content-free and the command is still read-only, ungated and bounded. The
    # census section is required on the wire with no negotiation, so `nookctl`
    # and the daemon must come from the same pin: a skew fails the command
    # closed as `invalid_response` rather than print an unaccounted number.
    #
    # The chunked decode that comparison measures ships with this pin — the span
    # scan (#346), the range parse (#348) and the range-by-range decode (#350) —
    # but has no production caller. Nothing in `src/` outside the decoder's own
    # module reaches `scanNativeSpans`, `parseNativeRanges` or
    # `decodeNoteDocumentNativeChunked`; only the census comparison calls
    # `compareChunkedProjection`. Reads and writes still take the
    # whole-document decode.
    #
    # The read path does change shape, additively to the body protocol the
    # previous pin introduced. Decoding a stored document and serialising it to
    # Markdown now run in one long-lived worker thread, one job at a time: a read
    # goes there from its first attempt when its stored document is over
    # `WORKER_ROUTING_CHARS` (32,768 characters) or when it offered to take a
    # declared body, and stays on the main thread below that, where the handover
    # would cost more than the work (#342). The worker receives the derived
    # placeholder key, never the database key, and every decision — the lock
    # check, the content refusal, the write path — stays on the main thread. A
    # worker that times out, runs out of heap or crashes does not stop the
    # daemon: a read that offered a body answers `unavailable`, the categorical
    # answer an unreadable note already got, and a read that made no offer falls
    # back to projecting inline with a byte-identical result. Three deaths inside
    # a minute make the worker path answer `unavailable` for thirty seconds. Each
    # death is logged as a closed `projection.worker.exit` record carrying a
    # reason of `timeout`, `heap` or `crash` and nothing else. The daemon now
    # refuses to start when the worker entry is missing from the build, so a
    # broken package fails at startup rather than one read at a time.
    #
    # A large row projected on the main thread now takes a process-wide single
    # slot, and a read that finds it held drops its row, waits under its own
    # request budget and re-takes its snapshot — re-checking the revision and the
    # lock — instead of queueing with the row in memory (#343). A caller that
    # negotiated no body never sees `busy` from that gate. It is inert on this
    # host: every snapshot read still refuses a row over
    # `STORED_CONTENT_READ_BYTES` (262,144 bytes) before the slot can be reached,
    # which needs `MAIN_THREAD_ROW_CHARS` (262,144 UTF-16 code units, never more
    # than the UTF-8 bytes of the same text), so the gate is exercised only by
    # tests until upstream #337 raises that refusal.
    #
    # The census classifies each note through the same route, so a corpus census
    # no longer decodes every large note on the main thread; a note whose row it
    # could not project is reported `unavailable` instead of being decoded inline
    # with no permit.
    #
    # The rest is refactoring and tooling with no deployed answer behind it.
    # #340 splits the size-limit registry into admission, request-body,
    # response-body, large-body-slot and composition-relay entries without
    # changing a value — `ADMISSION_ROW_BYTES` stays 262,144, the old
    # `WIRE_BODY_BYTES` of 524,288 becomes both `REQUEST_BODY_BYTES` and
    # `RESPONSE_BODY_BYTES`, and the native document bound splits into a decode
    # and an emit entry (both 262,144). #341 moves the stored-content decode and
    # the Markdown projection into `stored-content-projection.ts`; #345 folds the
    # native decode over spans of top-level nodes inside the decoder module, with
    # a test-only span boundary. #344 measures a block's canonical bytes once per
    # block instead of building the canonical string, with an equivalence test
    # against the old serialiser. #349 is prettier on fifteen files and #347
    # names the bernie fork in NookBridge's own `AGENTS.md`. `package.json` and
    # `package-lock.json` are unchanged between the two pins, so `npmDepsHash`
    # is unchanged and the package still builds.
    #
    # One upstream detail to know about, which this pin does not require: the
    # upstream non-Nix installer now renders `MemoryAccounting=yes` and
    # `MemoryMax=4G` into the unit it writes (`scripts/install-systemd.sh`), on
    # the reasoning that the worker is a second V8 heap inside the service.
    # `modules/nookbridge.nix` renders the unit that runs here and now sets
    # `MemoryMax = "4G"` to match it.
    #
    # Earlier pin 654305e: the merge of NookBridge #300, where a note is no longer
    # refused whole because one block has no Markdown spelling: the codec is
    # asked block by block, and only the block it cannot spell is preserved
    # byte for byte while the rest of the note stays editable. Validation and
    # reference-check refusals still fail the note, size and depth limits stay
    # the decoder's own bound, hostile markup is never preserved, and a throw
    # the codec did not classify fails closed. Empty paragraphs, callouts and
    # blockquotes gained explicit Markdown spellings so they round-trip instead
    # of being demoted.
    #
    # Earlier pin 1ab220c: The operator census reports serializer refusals by
    # closed processing stage: validation, reference checking, Markdown
    # emission, round-trip, or unclassified. No write path changes.
    #
    # Earlier pin eea2fa0: The operator census reports serializer refusals by
    # closed code, and how many of those notes kept preserved blocks. No write
    # path changes.
    #
    # Earlier pin 23b9312: A preserved block may carry an
    # optional readable `text` rendered from its own bytes by the read-only
    # renderer, bounded per block and per document, and bound to the preimage
    # (NookBridge #297).
    #
    # Earlier pin 7a76299. The scoped census decides visibility for a named
    # note, so a search handle can be measured even when it is absent from the
    # narrower browser listing (NookBridge #296).
    #
    # Earlier pin d54c140. The query parser behind
    # `nookctl notes search --stdin` strips one trailing line terminator and
    # enforces the daemon's query bound (NookBridge #295).
    #
    # Earlier pin 51616b1. The census added in 30b3beb is exposed through
    # `nookctl notes edit-census`, an operator CLI client that is read-only and
    # ungated like browse/get (NookBridge #294).
    #
    # Earlier pin 30b3beb. The decoder can now say why a
    # note cannot be written rather than reporting every refusal the same way.
    # Every whole-document decode failure carries a closed internal reason and
    # one of five classes, and the worst fault decides the class, so a
    # document classed `uninterpretable` has been shown to contain nothing
    # hostile or over a limit. A failure raised before the body is scanned is
    # `unclassified` and is never preservable. Operators gain
    # `notes.edit-census`: read-only, counts only, visibility-filtered, capped,
    # and unreachable from the daemon's own RPC surface (#293).
    #
    # Earlier pin de7922e. A content edit no longer changes a
    # note's list kind. `notes.update` with a `content` patch and no
    # `listKind` substituted the default `simple-checklist`, so every
    # `task-list` became a plain checklist on its next edit, and echoing back
    # the body `notes.get` had just returned escaped the `:::nookbridge list`
    # fence into prose and emitted a second wrapper inside it, nesting a
    # checklist in a checklist on every save. The effective kind now comes from
    # the note's stored document, each wrapper keeps its own block kind, a
    # directive-free block falls back to the stored kind only when the note has
    # exactly one, and a directive-free body on a mixed-kind note is refused
    # before any mutator instead of guessed. An explicit `listKind` overrides
    # on both the versioned and legacy content paths. Header-stripped canonical
    # bodies go through the strict document parser: an exact echo is preserved
    # byte for byte, and a trimmed or noncanonical body is refused rather than
    # silently re-encoded (#290).
    #
    # Earlier pin 4822344. Ordinary note prose survives a read: both Markdown
    # serializers escaped `_` and `\` unconditionally, so
    # `invalid_request` read back as `invalid\_request` and `C:\temp` as
    # `C:\\temp`, and echoing a body unchanged wrote the corruption into the
    # note. An underscore with a word character either side cannot open or
    # close emphasis, and a backslash is an escape only before a character the
    # format escapes; those two cases are now left alone, and the parser
    # accepts them so the serializer still verifies its own output. Genuine
    # syntax (`_emphasis_`, backslashes before punctuation, brackets,
    # backticks) still escapes. `maxContentBytes` rises from 4,096 to 27,000,
    # lifting the ceiling that made ordinary notes unrewritable. Which limit a
    # caller meets first depends on the note's shape: a note containing a
    # single inline text above 8,192 bytes, or a body above 27,000 bytes, can
    # still be read but not written; above the 65,536-byte response budget a
    # note is not returned at all. The worst-case frame arithmetic is recorded
    # beside the constant and tested for create, append and update (#289).
    #
    # Earlier pin 25c7f74: the production recovery bundle no longer requires
    # `notesnook-logs.db`. This runtime never initialises Notesnook core
    # logging, so that file is never created and the old three-member contract
    # made `bundle inspect` report `partial` and refused every reinitialize and
    # rollback on a real deployment. The two data databases remain required;
    # the log database is planned, quarantined, and restored only when present,
    # and a corrupt optional member is quarantined instead of blocking recovery
    # (#287).
    #
    # Earlier pin 279533b. Note bodies are editable again:
    # `notes.update` carrying `content` was refused for every app-authored note
    # because the write path decoded the stored HTML strictly before looking at
    # the incoming Markdown, and markup the model does not represent (styles,
    # ids, entities, unmodelled elements) failed that grammar. Unrepresentable
    # blocks are now preserved byte-for-byte instead of refused, what counts as
    # preservable is decided rather than assumed (presentational properties
    # only, no resource-loading or executing CSS functions, no `var()`), and an
    # unchanged `notes.get` body echoed back to `notes.update` advances the
    # revision and writes the stored document untouched (#283). Appended list
    # fragments stay lists and the read projection no longer escapes plain
    # parentheses.
    #
    # That same revision also carries #282, which serializes note reads
    # against writes: an append advances `dateEdited` and then replaces the
    # content row, and a reader could previously pair the new revision with the
    # old body. Readers now share the database mutex and take one snapshot.
    #
    # Previous pin 05a9ac6: `notes.sync` may flush the durable
    # queue when the install sets the optional `upload` key, so a note edited in
    # the Notesnook app no longer waits for a root operator run; the default
    # stays `attributed`, which keeps the strict marker gate (#281).
    #
    # Previous pin 040f0f2: `notes.locked_note_proof` is in
    # the custom allowlist and is admitted only when the policy can evaluate a
    # settings context, so a policy that admits only get, update and delete no
    # longer reaches a diagnostic that exercises all three (#278). The note it
    # probes is authorized over every notebook it belongs to, the proof is
    # bound to the resolution that was authorized instead of resolving the path
    # a second time, and a denied cross-listing answers as a missing note does.
    #
    # Earlier pin bd42250: the operator socket listener admits at most 64
    # connections, drops one that sends nothing for ten seconds, and drops any
    # connection after a minute, so a local peer cannot open connections
    # without limit and keep them open indefinitely (#277). The idle timer is
    # cleared once a request arrives, so a slow sync or upload is not mistaken
    # for an idle peer; a refusal is a silent close, and the protocol is
    # unchanged.
    #
    # Earlier pin ae79d6c: note authorization resolves a note's notebook paths
    # from a snapshot taken for that request instead of from the index built at
    # startup, so renaming or moving a notebook into a denied path takes effect
    # immediately rather than at the next restart; a snapshot that cannot be
    # built is answered as `service_unavailable` (#276). That pin also carried a
    # documentation-only update to the remediation table (#275).
    #
    # Earlier pin 9da0537: a SQLCipher key containing `"` or `\` is refused at
    # every site that builds a `key=` pragma instead of being stripped, so a
    # database is never opened with a passphrase the operator did not supply
    # (SR-8, #274).
    #
    # Earlier pin 0de82c9: an empty sync drain now needs the database status to
    # resolve to exactly `false`, so marks alone cannot start a wholesale
    # upload, and `notes.sync` maps to the settings operation `edit` instead of
    # `read` (SR-7, #273).
    #
    # Earlier pin 73b4e42: the operator credential helper reads the peer's
    # groups from SO_PEERGROUPS on the accepted socket instead of
    # `/proc/<pid>/status`, so the group list is the one the kernel captured
    # when that peer connected and no longer follows whichever process holds
    # the pid at lookup time (#272).
    #
    # Earlier pin a145cf0: the
    # operator socket serves one request per connection and resolves peers
    # without blocking the event loop (#268); a custom service policy drops
    # `notes.search` unless `notes.get` is also allowed, because search matches
    # note bodies (#269); opaque placeholder tokens are keyed with an HMAC
    # derived from the database key, so they no longer confirm a guess about
    # withheld content (#270); and the security notes state that operator-group
    # membership equals upload authority (#271).
    #
    # Earlier pin 812ff19: `nookctl`
    # exits 4 when `notes` or `tree` refuses categorically (denied, locked,
    # missing, conflict), so scripts no longer read a refusal as success (#265);
    # a notebook-less operator create now meets a `<root>` create-deny (#266);
    # and the daemon socket drops operator-only method literals like unknown
    # methods and answers an id-form get, append or update on a missing note
    # as `permission_denied` (#267).
    #
    # Earlier pin 009129b: adds terminal-confirmed
    # operator upload approval (S7a-6, #254), opaque-block editing that keeps
    # notes with images, attachments or embeds editable (D6-1, #256), the
    # operator-only path diagnostic (#262), and multi-notebook authorization
    # (#263). The operator listener now admits only `nookbridge-operators`,
    # which is what lets the host grant it to `nookop` alone (SR-9).
    # Note that D6-1 drops `notes.delete` from the legacy `readWriteNoDelete`
    # profile; the deployed policy here is an explicit `readPolicy` that still
    # includes `notes.delete`, so production behaviour is unchanged.
    #
    # Earlier pins: after PRs #252 and #253. #252 makes operator
    # pagination usable: `nookctl notes browse` and `tree list` now print the
    # cursor the daemon hands back, so every page after the first is reachable.
    # #253 fixes note reads that have a title but no body: they used to be
    # serialized as invalid, dropped with the connection, and reported to the
    # caller as `service_unavailable`; they now return `contentStatus: "ok"`
    # with an empty Markdown body. `allowEmpty` is scoped to the note-content
    # call site, so the operator view/preimage projections still require a
    # non-empty body. The 65,536-byte response frame and its exact JSON byte
    # accounting are unchanged from the previous pin.
    #
    # Earlier pin 7a76299: `notes.edit-census --handle <handle>` reported `missing` (not_found) for
    # a note `notes.search-operator` had just returned a handle for and
    # `notes.get` served, because the scoped census looked the note up only in
    # the visibility listing. The listing is narrower than what the read path
    # serves, so a named note is now decided directly by the visibility layer.
    # Deciding can fail, so it is three-valued: admitted, hidden, or
    # undecidable — an undecidable note is `service_unavailable`, not
    # `not_found`, and a hidden one is still reported missing without its
    # snapshot being read. The corpus census is unchanged in scope: it still
    # enumerates the listing, which is bounded upstream at 256 notes.
    #
    # Earlier pin dc89bf7: 2 commits after its own predecessor (revCount 729
    # to 731).
    #
    # Earlier pin e387cb68: 2 commits after its own predecessor (revCount 731
    # to 733). It was the merge of #307, which let a note with a title and no
    # body be decided by its own visibility and lock signals instead of being
    # withheld as undecidable.
    #
    # The pin before this one `91821b8` was 2 commits after its own predecessor
    # (revCount 733 to 735) and was the merge of #309, which lets a note that has
    # a title and no body be deleted. Core reads rows with `select *`, so such a
    # note carries `contentId: null`; the write projection rejected that as a
    # malformed identifier before the revision, lock and conflict guards ran, so a note
    # `notes.get` served could not be trashed. Metadata-only edits on such a
    # note now work too. Before an absent body is read as unlocked the seam
    # queries the note's incoming relations — the direction core stores a Vault
    # lock in — so a Vault-linked note, or an unanswerable probe, still refuses
    # with `vault_locked`, and a note naming a content row that has not arrived
    # refuses with `sync_required`.
    #
    # The pin before this one `c1871cda` was 2 commits after its own predecessor
    # (revCount 735 to 737) and was the merge of #311, which makes a Vault link
    # lock a note even when the note has a readable content row. Core stores the
    # lock as a `vault -> note` relation rather than a column, so a content
    # record reading `locked: false`, or carrying no marker, is no longer proof
    # that the note is unlocked; discovery, `notes.get` and the write seam
    # consult the incoming relation.
    #
    # Earlier pin `59a4c203c569f3332e79d9709e46ed87d8c53f05`: 2 commits after
    # its own predecessor (revCount 737 to 739). It was the merge of #313,
    # which stops the operator path diagnostic from describing a locked note's
    # body. That diagnostic reports body shape, and it decided from the stored
    # content record's own marker, so a note the vault has linked was still
    # described whenever the record read `locked: false`; it now asks the same
    # lock rule as discovery, `notes.get` and the write seam, and refuses.
    #
    # The pin before this one `ebc3dc8ebd0fc2109848b836dbeff9338bd46688` was 7
    # commits after its own predecessor (revCount 739 to 746) and is the merge
    # of #314, which makes a recovery leave state the service
    # user can open and lets live login read the systemd credential key. Fresh
    # members created by a reinitialize now take the state root's owner instead
    # of the operator's, and the auth commands read the key from the systemd
    # credential slot rather than a development key file beside the state.
    #
    # Earlier pin `32b2441f1d7c666d5aa6f5e730221aff2f369b78`: 13 commits
    # after the previous pin `f5e1b39a2f91db2f53edf3f4040795f29ff70e66`
    # (revCount 800 to 813) and is the merge of #338, which completes the return
    # trip of the framing work: a `notes.get` whose Markdown does not fit one
    # frame comes back as a declared response body when the caller offers to
    # accept one (`accept: { bodyBytes }`), instead of being withheld as
    # `oversize`. The client still sends the read as a single frame first and
    # retries with `accept` only after an `oversize` answer, so a read that fits
    # is byte-identical to before and a protocol-1 daemon sees no change.
    #
    # On this host that means a note whose stored content row (the stored `data`
    # string, measured as UTF-8) is at or under `STORED_CONTENT_READ_BYTES`
    # (262,144 bytes) can read back whole instead of being withheld once its
    # projection passes the 65,536-byte response frame. That needs all of: a
    # client that has probed protocol 2, the body slot free, Markdown within the
    # smaller of the offer and `WIRE_BODY_BYTES`, and text a raw body can carry —
    # no lone surrogate, no disallowed control character. A note that fails one of
    # those size or text conditions keeps the single-frame bound and answers
    # `oversize` as before; a held slot answers `busy`, described below.
    #
    # The stored-row threshold is still the binding limit: a row over it is
    # refused before any projection runs and answers `unavailable`, and the wire
    # bound is twice that row (`WIRE_BODY_BYTES`) as a budget choice rather than
    # a proven ceiling, so a note can still answer `oversize` below both. Those
    # content bounds are staging values — the intended ceiling is Notesnook's
    # own, and the document-worker work tracked upstream as #337 replaces them.
    #
    # The accepted method set, the service-configuration schema and the daemon's
    # read-policy allowlists are untouched by these 15 files, so no method becomes
    # reachable that was not reachable before. What does change is the shape of an
    # answer to a method already reachable: the daemon's frame parser now accepts
    # a top-level `accept` key on `notes.get`, and an accepted read takes the
    # daemon's single process-wide large-body slot — the same slot a received
    # request body takes.
    #
    # That slot is the operational change to know about. A second large read or
    # write while it is held is refused `busy`, so a large note that used to come
    # back as a successful `oversize` result with its metadata can now come back
    # `busy`; a body that fails its length, digest or UTF-8 check, or whose
    # deadline expires, comes back `service_unavailable`; and a client that offers
    # `accept` and then stops reading holds the slot until the 30-second send
    # deadline, during which every other large read or write on the daemon is
    # refused `busy`. Each accepted read also holds its converted Markdown, and
    # the daemon converts a note twice when the MCP client retries after
    # `oversize` — once for the plain read, once for the accepted one. That retry
    # rule lives in the MCP client only: the daemon will send a body to any
    # admitted peer that offers `accept`, large note or not.
    #
    # `package.json` and `package-lock.json` are unchanged between the two pins
    # (`3e66ec318517ebe57647ba5690be0e33ccd89e81` and
    # `7f64f260509d243173dc6414a54ddc19b3c1daa4`), so `npmDepsHash` is unchanged.
    #
    # This revision `f5e1b39a2f91db2f53edf3f4040795f29ff70e66` is 3 commits
    # after the previous pin `7c56dbdba4491a8200f2a1fff5d5f7784263d72c`
    # (revCount 797 to 800). `package.json` and `package-lock.json` are
    # unchanged between the two pins, so `npmDepsHash` is unchanged.
    #
    # This revision `7c56dbdba4491a8200f2a1fff5d5f7784263d72c` is 3 commits
    # after the previous pin `9acb0e2d0e5679eb0231318d2c00869e2c3158ca`
    # (revCount 794 to 797). No npm dependency manifest changed across it, so
    # `npmDepsHash` is unchanged.
    #
    # The revision before it `9acb0e2d0e5679eb0231318d2c00869e2c3158ca` is 24
    # commits after `308cc3949e30dd372bd016d530bbfe11c9e40eca`
    # (revCount 770 to 794).
    #
    # The pin before that `308cc3949e30dd372bd016d530bbfe11c9e40eca` was 2
    # commits after the previous pin `7f2740c36c7d9beada833b5162d2d5274d106ea1`
    # (revCount 768 to 770) and adds an optional `operatorAccess` block to the
    # service configuration (upstream PR #328). It maps principals — a group or a
    # user — to the capability families `discover`, `read`, `write`, `conflict`
    # and `admin`. The gate is the first step of the operator authorizer, so a
    # peer holding no grant for the method's family is refused before its handle
    # is resolved and before any lock state or notebook policy is read; `admin`
    # is grantable only to `nookbridge-operators`, whose methods carry upload
    # approval. The families cover the OPERATOR socket only: the daemon socket
    # keeps its separate closed `readPolicy` allowlist, which this block does not
    # touch.
    #
    # This deployment is unaffected unless the service configuration gains the
    # block, which is a separate change: `modules/nookbridge/service.json` does
    # not carry one, and with no block the implicit policy still grants every
    # family to `nookbridge-operators` by name. `nookop` is admitted that way: its
    # primary group is `nookop` and it holds `nookbridge-operators` only in
    # `extraGroups` (`modules/nookbridge.nix`, the `nookop` user block), so the
    # name match is what admits it, exactly as before. No account here has that
    # group as its effective group — `nookop` does not, and `hermes` is asserted
    # never to hold the group at all (`hosts/nxc/hermes/configuration.nix`) — so
    # the effective-gid rule cannot change who is admitted on this host.
    # A block, if one is ever added, REPLACES that implicit entry: it must list
    # `nookbridge-operators` itself to keep any family for the packaged operator
    # path.
    #
    # One upstream default-path rule does change: with no block the base group's
    # gid is resolved at startup and a grant matches a peer by supplementary
    # group name OR by effective gid (`operator-capabilities.ts`,
    # `createOperatorAccessPolicy`). That widens admission only for an account
    # whose effective group is `nookbridge-operators`, which was previously
    # refused everything because the peer helper's group list never names the
    # effective group. The lookup is the base group's own record; if it fails or
    # returns nothing, the policy keeps the unresolved sentinel and matches by
    # name alone, which is the old behaviour — fail-closed, never fail-open.
    # No npm dependency manifest changed across the two revisions, which is why
    # `packages/nookbridge.nix` keeps the same `npmDepsHash` and the package
    # still builds.
    #
    # The revision it replaces,
    # `7f2740c36c7d9beada833b5162d2d5274d106ea1`, was 2 commits after its own
    # predecessor `bf365febeb1ac3c5083e08c501600eadbe0768eb` (revCount 766 to
    # 768) and recorded the five requests the operator socket drops before
    # dispatch: an unparseable frame, an unusable declared length, a frame that
    # overflows the limit, a method this socket does not carry, and a peer it
    # cannot identify. Each recorded `no_reply` with the fixed method
    # `(unattributed)`; the wire was unchanged.
    #
    # The refusal path still exists upstream at this revision, and it fires only
    # when the option is absent: a daemon started WITHOUT `liveConflictResolve`
    # refuses both `notes.resolve-conflict` and `notes.abandon-resolve` with
    # `service_unavailable` (`src/nookd.ts:439` reads the option). It does not
    # fire here, because the shipped entry point SETS it
    # (`productionStartupOptions`), which is what `nookd --config …` in
    # `modules/nookbridge.nix` starts — so live conflict resolve is live on this
    # host. The settings a host renders are a closed schema (the
    # `upload`/`defaults`/`overrides` sections in
    # `modules/nookbridge/settings.nix`), so a host cannot set the option either
    # way: disabling the surface means an upstream change and a re-pin, not a
    # host-side toggle.
    #
    # Before that, `cb08bc66ea64dac343510c5ec0189b6e1b9c7ad0` was 3 commits after
    # its predecessor and added the startup `startup.capabilities` record, which
    # reports whether each optional capability was built. Every field there other
    # than the event name is a boolean, and it changed no answer — it made one
    # attributable.
    #
    # Before that, `dcde2b58fe1104c8dcd7455d7ec409d6131abaa3` was 3 commits
    # after its predecessor
    # `b98eb8bb906ff6d46bad6cf6fda8a615ada8a791` (revCount 758 to 761) and
    # enabled live keep-both conflict resolve at the shipped entry point,
    # keeping that gate off by default.
    nookbridge = {
      url = "git+https://git.montycasa.net/patrick/NookBridge?rev=e75e3c017bff51f871a06caff3439d9a0589ddc3";
      flake = false;
    };

    # The Philly Masters Pool application, pinned to the merged commit that
    # first renders standings. The application lives in its own public
    # repository and is consumed here as source: its own flake is a development
    # convenience, and ./packages/philly-masters.nix builds it against this
    # flake's nixpkgs so a host has one package universe rather than two.
    philly-masters = {
      url = "git+https://git.montycasa.net/patrick/philly-masters?rev=18cceb9e4d528431f2b31e0708df1fdc17941e4b";
      flake = false;
    };

    # Heimdall — the read-only switch console. Pinned to a reviewed commit: this
    # is the only thing on the network permitted to read switch state, so what
    # runs is exactly what was reviewed, not whatever main happens to be.
    heimdall = {
      url = "git+https://git.montycasa.net/patrick/heimdall?rev=1fbb4ef333475a0b237b579bec5e68f6fad9303e";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-hermes-agent = {
      url = "github:NousResearch/hermes-agent/v1.0.0";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    hermes-webui = {
      url = "github:nesquena/hermes-webui/v0.52.492";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ self, nixpkgs, nixpkgs-unstable, home-manager, disko, sops-nix, nix-flatpak, plasma-manager, nix-hermes-agent, hermes-webui, ... }:
  let
    # Modules shared by every NixOS host: sops secret wiring, the home-manager
    # NixOS module, and the common home-manager settings. Each host appends its
    # own modules after this list to extend the shared configuration.
    commonModules = [
      sops-nix.nixosModules.sops
      home-manager.nixosModules.home-manager
      {
        home-manager = {
          useGlobalPkgs = true;
          useUserPackages = true;
          backupFileExtension = "backup";
          extraSpecialArgs = { inherit inputs; };
          sharedModules = [ sops-nix.homeManagerModules.sops ];
        };
      }
    ];
  in {
    packages.x86_64-linux = {
      opencode-v2 = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/opencode-v2.nix { };
      opencode-goal-plugin = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/opencode-goal-plugin.nix { };
      opencode-usage-lens = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/opencode-usage-lens.nix { };
      opencode-failover-plugin = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/opencode-failover-plugin.nix { };
      opencode-api = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/opencode-api.nix { };
      provider-usage-graph = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/provider-usage-graph.nix { };
      logseq-db = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/logseq-db.nix { };
      # ser2net bridge image for the HA USB offload (packages/ser2net-bridge.nix).
      # The TrueNAS compose template (packages/ser2net-bridge-compose.nix) is for a
      # later phase; nothing renders it yet.
      ser2net-bridge = nixpkgs.legacyPackages.x86_64-linux.callPackage ./packages/ser2net-bridge.nix { };
      # Antigravity CLI carries an unfree licence, and `legacyPackages` above
      # defaults to allowUnfree = false, which makes the licence check fail
      # evaluation rather than the build. This instantiation permits it; hosts
      # consume the result the same way they consume the packages above.
      antigravity-cli = (import nixpkgs {
        system = "x86_64-linux";
        config.allowUnfree = true;
      }).callPackage ./packages/antigravity-cli.nix { };
    };

    # `nix fmt` formats the tree with this.
    formatter.x86_64-linux = nixpkgs.legacyPackages.x86_64-linux.nixfmt-tree;

    ## tesseract ##
    nixosConfigurations.tesseract = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        ./hosts/tesseract
        disko.nixosModules.disko
        {
          home-manager.users.patrick = import ./users/patrick/hosts/tesseract/home.nix;
          home-manager.users.lina = import ./users/lina/hosts/tesseract/home.nix;
          home-manager.sharedModules = [
            nix-flatpak.homeManagerModules.nix-flatpak
            plasma-manager.homeModules.plasma-manager
          ];
        }
      ];
    };

    ## murdock ##
    nixosConfigurations.murdock = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        ./hosts/murdock
        disko.nixosModules.disko
        {
          home-manager.users.patrick = import ./users/patrick/hosts/murdock/home.nix;
          home-manager.users.lina = import ./users/lina/hosts/murdock/home.nix;
          home-manager.sharedModules = [
            nix-flatpak.homeManagerModules.nix-flatpak
            plasma-manager.homeModules.plasma-manager
          ];
        }
      ];
    };

    ## rescue ##
    nixosConfigurations.rescue = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
        ./hosts/rescue
      ];
    };

    ## nixbook installer ##
    nixosConfigurations.nixbook-installer = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
        ./hosts/nixbooks/nixbook-installer
      ];
    };

    ## ali-book ##
    nixosConfigurations.ali-book = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nixbooks/ali-book ];
    };

    ## emma-book ##
    nixosConfigurations.emma-book = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nixbooks/emma-book ];
    };

    ## cora-book ##
    nixosConfigurations.cora-book = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nixbooks/cora-book ];
    };

    ## plasma-vm-nixos ##
    nixosConfigurations.plasma-vm-nixos = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        ./hosts/plasma-vm-nixos
        {
          home-manager.users.patrick = import ./users/patrick/hosts/tesseract/home.nix;
          home-manager.sharedModules = [
            nix-flatpak.homeManagerModules.nix-flatpak
            plasma-manager.homeModules.plasma-manager
          ];
        }
      ];
    };

    ## nxc-base ##
    nixosConfigurations.nxc-base = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/nxc-base ];
    };

    ## pihole-native-test ##
    nixosConfigurations.pihole-native-test = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/pihole-native-test ];
    };

    ## pihole1 ##
    nixosConfigurations.pihole1 = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; outputs = self; piholeHostName = "pihole1"; };
      modules = commonModules ++ [ ./hosts/nxc/pihole ];
    };

    ## pihole2 ##
    nixosConfigurations.pihole2 = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; outputs = self; piholeHostName = "pihole2"; };
      modules = commonModules ++ [ ./hosts/nxc/pihole ];
    };

    ## lxc-tailscale ##
    nixosConfigurations.lxc-tailscale = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/lxc-tailscale ];
    };

    ## nix-fury ##
    nixosConfigurations.nix-fury = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nix-fury ];
    };

    ## yondu ##
    nixosConfigurations.yondu = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/yondu ];
    };

    ## bifrost ##
    nixosConfigurations.bifrost = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/bifrost ];
    };

    ## local-proxy ##
    nixosConfigurations.local-proxy = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/local-proxy ];
    };

    ## jellyfin ##
    nixosConfigurations.jellyfin = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/jellyfin ];
    };

    ## audiobookshelf ##
    nixosConfigurations.audiobookshelf = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/audiobookshelf ];
    };

    ## obsidian ##
    nixosConfigurations.obsidian = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/obsidian ];
    };

    ## immich ##
    nixosConfigurations.immich = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/immich ];
    };

    ## homepage ##
    nixosConfigurations.homepage = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/homepage ];
    };

    ## omada ##
    nixosConfigurations.omada = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/omada ];
    };

    ## endurain ##
    nixosConfigurations.endurain = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/endurain ];
    };

    ## mofi ##
    nixosConfigurations.mofi = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/mofi ];
    };

    ## mealie ##
    nixosConfigurations.mealie = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/mealie ];
    };

    ## ERPNext ##
    nixosConfigurations.erpnext = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/dev/erpnext ];
    };

    ## grist ##
    nixosConfigurations.grist = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/grist ];
    };

    ## pocket-id ##
    nixosConfigurations.pocket-id = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/pocket-id ];
    };

    ## nextcloud ##
    nixosConfigurations.nextcloud = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nextcloud ];
    };

    ## onlyoffice ##
    nixosConfigurations.onlyoffice = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/dev/onlyoffice ];
    };

    ## forgejo ##
    nixosConfigurations.forgejo = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; nixosConfigurations = self.nixosConfigurations; };
      modules = commonModules ++ [ ./hosts/nxc/forgejo ];
    };

    ## omnitools ##
    nixosConfigurations.omnitools = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/omnitools ];
    };

    ## frigate ##
    # As of the 2026-12-22 cutover, `frigate` is the NixOS VM on Stark
    # (Proxmox VM 142) with the Coral passed through. The LXC definition is kept
    # under hosts/nxc/frigate-lxc for rollback until CT 116 is destroyed
    # (frigate-stark-vm plan S33); it is no longer a nixosConfiguration.
    nixosConfigurations.frigate = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        disko.nixosModules.disko
        ./hosts/nxc/frigate
      ];
    };

    ## paperless-ngx ##
    nixosConfigurations.paperless-ngx = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/paperless-ngx ];
    };

    ## searxng ##
    nixosConfigurations.searxng = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/searxng ];
    };

    ## wallabag ##
    nixosConfigurations.wallabag = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/wallabag ];
    };

    ## heimdall ##
    nixosConfigurations.heimdall = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/heimdall ];
    };

    ## phillymasters ##
    # The Philly Masters pool, on its own guest so a deploy or a restore is
    # scoped to the pool. Same module as the VPS in March.
    nixosConfigurations.phillymasters = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/phillymasters ];
    };

    # The same pool as an Incus system container, the shape it takes when it moves between a home
    # Incus host and a game-week cloud host (hosts/phillymasters/README.md). Not deployed yet.
    # Named -incus until the Proxmox guest above is retired; then it takes the plain name.
    nixosConfigurations.phillymasters-incus = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/phillymasters/phillymasters ];
    };

    # The home Incus host: a small NixOS VM on Proxmox that runs the pool's container
    # off-season (hosts/phillymasters/README.md).
    nixosConfigurations.pm-vm-home = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/phillymasters/pm-vm-home ];
    };

    # The cloud Incus host: a Linode that runs the pool's container during a game
    # (hosts/phillymasters/README.md). Installed with nixos-anywhere, hence disko.
    nixosConfigurations.pm-vm-cloud = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        disko.nixosModules.disko
        ./hosts/phillymasters/pm-vm-cloud
      ];
    };

    ## karakeep ##
    nixosConfigurations.karakeep = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/karakeep ];
    };

    ## logseq ##
    nixosConfigurations.logseq = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [ ./hosts/nxc/logseq ];
    };

    ## ollama ##
    # The Tesla P4 guest on Starlord (VM 124), the VM-path replacement for the
    # retired LXC 113. The VM modules own this attribute (S111): the card, the
    # driver pin and the CUDA set are all the guest's.
    nixosConfigurations.ollama = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        disko.nixosModules.disko
        ./hosts/ollama
      ];
    };

    ## hermes ##
    nixosConfigurations.hermes = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = commonModules ++ [
        { nixpkgs.overlays = [
          nix-hermes-agent.overlays.default
          (final: prev: {
            hermes-relay = final.callPackage ./packages/hermes-relay.nix { };
          })
        ]; }
        ./hosts/nxc/hermes
        hermes-webui.nixosModules.default
      ];
    };

    # Stage 8 VM isolation gate: real `pkgs.testers.nixosTest`
    # proving service/client user/group separation, socket ACL access
    # for a nookbridge-clients member, denial of state/credential
    # visibility for that same member, denial of socket access for an
    # outsider, and absence of the runtime-generated fixture secret
    # in the built package output directory. The test is self-contained: it
    # defines its own users/groups, state/runtime dirs, root-only
    # oneshot secret-fixture service, and nookd.service whose only
    # difference from the production unit is `ExecStart` (a Python
    # AF_UNIX stub). The production module evaluation / service-
    # boundary static structure is covered by
    # `checks.x86_64-linux.nookbridge-service`; live application
    # behaviour (RPC handlers, native SQLite) is covered by the
    # NookBridge repo's own test suite.
    checks.x86_64-linux.nookbridge-isolation =
      nixpkgs.legacyPackages.x86_64-linux.testers.nixosTest
        (import ./tests/nookbridge-isolation.nix {
          lib = nixpkgs.lib;
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          inherit inputs;
        });

    # Non-gate Stage 9 drill (this does NOT close G2): generated encrypted
    # fixture, real recovery CLI, restart/access checks, and the framed server
    # with a test-chosen policy in a throwaway VM. The daemon is a stub and the
    # corrupted bundle is never recovered.
    checks.x86_64-linux.nookbridge-recovery =
      nixpkgs.legacyPackages.x86_64-linux.testers.nixosTest
        (import ./tests/nookbridge-recovery.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          inherit inputs;
        });

    # Stage 9 G2: production module/daemon bundle recovery under TCG.  This
    # check uses the pinned production package and the real sops/Systemd
    # credential path; it is separate from the non-gate stub drill above.
    checks.x86_64-linux.nookbridge-production-recovery =
      nixpkgs.legacyPackages.x86_64-linux.testers.nixosTest
        (import ./tests/nookbridge-production-recovery.nix {
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          inherit inputs;
        });

    # Pure settings-module check: inline Nix settings are rendered to the
    # same closed JSON schema consumed by nookd, with null option fields
    # removed and invalid override selectors rejected at evaluation time.
    checks.x86_64-linux.nookbridge-settings =
      import ./tests/nookbridge-settings.nix {
        lib = nixpkgs.lib;
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
      };

    # Integration check: evaluate the production module with inline settings
    # and verify the generated /etc payload and ownership contract.
    checks.x86_64-linux.nookbridge-settings-module =
      import ./tests/nookbridge-settings-module.nix {
        lib = nixpkgs.lib;
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        inherit inputs;
      };

    checks.x86_64-linux.nookbridge-service = let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      cfg = self.nixosConfigurations.hermes.config;
      service = cfg.systemd.services.nookd.serviceConfig;
      configFile = ./modules/nookbridge/service.json;
      settingsEtc = cfg.environment.etc."nookbridge/settings.json";
      execStart = nixpkgs.lib.escapeShellArg service.ExecStart;
      credentialCount = builtins.length service.LoadCredential;
      credentialDb = nixpkgs.lib.escapeShellArg (builtins.elemAt service.LoadCredential 0);
      credentialSettings = nixpkgs.lib.escapeShellArg (builtins.elemAt service.LoadCredential 1);
      credentialPath = toString cfg.sops.secrets."nookbridge-db-key".path;
      nookbridgePackage = pkgs.callPackage ./packages/nookbridge.nix { inherit inputs; };
      operatorProvision = builtins.head (builtins.filter (p: p.name == "nookbridge-provision") cfg.environment.systemPackages);
      operatorSync = builtins.head (builtins.filter (p: p.name == "nookbridge-sync") cfg.environment.systemPackages);
      operatorRecovery = builtins.head (builtins.filter (p: p.name == "nookbridge-recovery") cfg.environment.systemPackages);
    in pkgs.runCommand "nookbridge-service-boundary-check" {
      nativeBuildInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.jq ];
    } ''
      ${pkgs.jq}/bin/jq -e '
        .stateDir == "/var/lib/nookbridge" and
        .socketPath == "/run/nookbridge/nookbridge.sock" and
        .socketGroup == "nookbridge-clients" and
        .backend == "systemd-credential" and
        .credentialName == "nookbridge-db-key" and
        .readPolicy == ["notes.search", "notes.status", "notes.list_notebooks", "notes.get", "notes.path_diagnostic", "notes.create", "notes.append", "notes.update", "notes.delete", "notes.sync"]
      ' ${configFile} > /dev/null

      case ${execStart} in
        */bin/nookd\ --config\ /etc/nookbridge/service.json) ;;
        *) echo "unexpected nookd ExecStart" >&2; exit 1 ;;
      esac
      test ${toString credentialCount} = 2
      test ${credentialDb} = "nookbridge-db-key:/run/secrets/nookbridge-db-key"
      test ${credentialSettings} = "nookbridge-settings:/etc/nookbridge/settings.json"
      test ${nixpkgs.lib.escapeShellArg settingsEtc.user} = root
      test ${nixpkgs.lib.escapeShellArg settingsEtc.group} = root
      test ${nixpkgs.lib.escapeShellArg settingsEtc.mode} = 0640
      test ${nixpkgs.lib.escapeShellArg service.User} = nookbridge
      test ${nixpkgs.lib.escapeShellArg service.Group} = nookbridge-clients
      test ${nixpkgs.lib.escapeShellArg (toString service.RestrictAddressFamilies)} = 'AF_UNIX AF_INET AF_INET6'
      test ${nixpkgs.lib.escapeShellArg service.StateDirectory} = nookbridge
      test ${nixpkgs.lib.escapeShellArg service.StateDirectoryMode} = 0700
      test ${nixpkgs.lib.escapeShellArg service.RuntimeDirectory} = nookbridge
      test ${nixpkgs.lib.escapeShellArg service.RuntimeDirectoryMode} = 0750
      test ${nixpkgs.lib.escapeShellArg (toString service.MemoryAccounting)} = 1
      test ${nixpkgs.lib.escapeShellArg service.MemoryMax} = 4G
      test ${nixpkgs.lib.escapeShellArg cfg.sops.secrets."nookbridge-db-key".owner} = root
      test ${nixpkgs.lib.escapeShellArg cfg.sops.secrets."nookbridge-db-key".mode} = 0400

      assert_wrapper_line() {
        ${pkgs.gnugrep}/bin/grep -Fxq -- "$1" "$2"
      }

      for command in \
        ${operatorProvision}/bin/nookbridge-provision \
        ${operatorSync}/bin/nookbridge-sync \
        ${operatorRecovery}/bin/nookbridge-recovery; do
        test -x "$command"
        ${pkgs.gnugrep}/bin/grep -Fq -- 'id -u' "$command"
        ${pkgs.gnugrep}/bin/grep -Fq -- 'must be run as root' "$command"
        if [ "$command" = "${operatorRecovery}/bin/nookbridge-recovery" ]; then
          assert_wrapper_line "  --quiet --wait --collect --pipe \\" "$command"
        else
          assert_wrapper_line "  --quiet --wait --collect --pty \\" "$command"
        fi
        assert_wrapper_line "  --uid=nookbridge \\" "$command"
        if [ "$command" != "${operatorRecovery}/bin/nookbridge-recovery" ]; then
          assert_wrapper_line "  --gid=nookbridge-clients \\" "$command"
        fi
        assert_wrapper_line "  --property=WorkingDirectory=/var/lib/nookbridge \\" "$command"
        assert_wrapper_line "  --property=Environment=HOME=/var/lib/nookbridge \\" "$command"
        assert_wrapper_line "  --property=Environment=PATH=${pkgs.coreutils}/bin \\" "$command"
        assert_wrapper_line "  --property=LoadCredential=nookbridge-db-key:${credentialPath} \\" "$command"
        assert_wrapper_line "  --property=ProtectSystem=strict \\" "$command"
        assert_wrapper_line "  --property=ProtectHome=yes \\" "$command"
        assert_wrapper_line "  --property=NoNewPrivileges=yes \\" "$command"
        assert_wrapper_line "  --property=PrivateTmp=yes \\" "$command"
        assert_wrapper_line "  --property=PrivateDevices=yes \\" "$command"
        assert_wrapper_line "  --property=RestrictAddressFamilies='AF_UNIX AF_INET AF_INET6' \\" "$command"
        assert_wrapper_line "  --property=RestrictNamespaces=yes \\" "$command"
        assert_wrapper_line "  --property=ProtectKernelTunables=yes \\" "$command"
        assert_wrapper_line "  --property=ProtectKernelModules=yes \\" "$command"
        assert_wrapper_line "  --property=ProtectControlGroups=yes \\" "$command"
        assert_wrapper_line "  --property=LockPersonality=yes \\" "$command"
        assert_wrapper_line "  --property=RestrictRealtime=yes \\" "$command"
        assert_wrapper_line "  --property=RestrictSUIDSGID=yes \\" "$command"
        assert_wrapper_line "  --property=CapabilityBoundingSet= \\" "$command"
        assert_wrapper_line "  --property=AmbientCapabilities= \\" "$command"
        assert_wrapper_line "  --property=SystemCallArchitectures=native \\" "$command"
        assert_wrapper_line "  --property=ReadWritePaths=/var/lib/nookbridge \\" "$command"
        assert_wrapper_line "  --property=UMask=0077 \\" "$command"
        assert_wrapper_line "  --property=TimeoutStartSec=10min \\" "$command"
        assert_wrapper_line "  --property=RuntimeMaxSec=10min \\" "$command"
        ! ${pkgs.gnugrep}/bin/grep -Fq -- 'wantedBy' "$command"
      done
      assert_wrapper_line "  --unit=nookbridge-recovery-\$\$.service \\" ${operatorRecovery}/bin/nookbridge-recovery
      assert_wrapper_line "  --gid=nookbridge \\" ${operatorRecovery}/bin/nookbridge-recovery
      assert_wrapper_line "  --setenv=NOOKBRIDGE_STATE_DIR=/var/lib/nookbridge \\" ${operatorRecovery}/bin/nookbridge-recovery
      assert_wrapper_line "  ${nookbridgePackage}/bin/nookctl recover-local-state bundle \"\$@\"" ${operatorRecovery}/bin/nookbridge-recovery
      ${pkgs.gnugrep}/bin/grep -Fq -- 'systemctl is-active --quiet nookd' ${operatorRecovery}/bin/nookbridge-recovery
      ! ${pkgs.gnugrep}/bin/grep -Fq -- '/run/current-system/sw/bin/nookctl' ${operatorRecovery}/bin/nookbridge-recovery
      test -f ${nookbridgePackage}/libexec/nookbridge/dist/provision.js
      test -f ${nookbridgePackage}/libexec/nookbridge/dist/sync.js

      # Stage 8: structural assertions for the packaged nookctl wrapper.
      test -x ${nookbridgePackage}/bin/nookctl
      ${pkgs.gnugrep}/bin/grep -Fq -- 'dist/cli.js' ${nookbridgePackage}/bin/nookctl
      test -f ${nookbridgePackage}/libexec/nookbridge/dist/cli.js
      assert_wrapper_line "  --unit=nookbridge-provision.service \\" ${operatorProvision}/bin/nookbridge-provision
      assert_wrapper_line "  --unit=nookbridge-sync.service \\" ${operatorSync}/bin/nookbridge-sync
      assert_wrapper_line "  --setenv=NOOKBRIDGE_ENABLE_LIVE_AUTH=1 \\" ${operatorProvision}/bin/nookbridge-provision
      assert_wrapper_line "  --setenv=NOOKBRIDGE_ENABLE_LIVE_SYNC=1 \\" ${operatorSync}/bin/nookbridge-sync
      assert_wrapper_line "  --setenv=NOOKBRIDGE_STATE_DIR=/var/lib/nookbridge \\" ${operatorSync}/bin/nookbridge-sync
      assert_wrapper_line "  ${nookbridgePackage}/bin/nookbridge-provision-cli" ${operatorProvision}/bin/nookbridge-provision
      assert_wrapper_line "  ${nookbridgePackage}/bin/nookbridge-sync-cli" ${operatorSync}/bin/nookbridge-sync
      ! ${pkgs.gnugrep}/bin/grep -Fq -- 'nookbridge-sync-cli' ${operatorProvision}/bin/nookbridge-provision
      ! ${pkgs.gnugrep}/bin/grep -Fq -- 'nookbridge-provision-cli' ${operatorSync}/bin/nookbridge-sync
      touch "$out"
    '';
  };
}
