//
//  K1GPacket.swift
//  TripperDashPP
//
//  Encode and decode K1G envelopes. Mirrors fake_dash/protocol.py
//  (build_envelope, patch_seq) so tests on either side speak the same
//  bytes; `decode` differs on purpose (see its doc).
//
//  Wire layout (big-endian throughout):
//
//      [outer_len: u16]            ← patched after assembly
//      [seg_count: u16]
//      [pad: 4 bytes 0x00]
//      [marker: 02 01 00 05]
//      [magic: "K1G "]
//      [seq: u8]                   ← rolling, patched per-transmission
//      [segments…]
//
//  Each segment is a TLV:
//      [type: u8] [sub: u8] [seg_len: u16] [payload…]
//

import Foundation

struct K1GSegment: Equatable, Sendable {
    let type: UInt8
    let sub: UInt8
    let payload: Data

    nonisolated init(type: UInt8, sub: UInt8, payload: Data) {
        self.type = type
        self.sub = sub
        self.payload = payload
    }

    nonisolated init(type: K1G.SegType, sub: UInt8, payload: Data) {
        self.init(type: type.rawValue, sub: sub, payload: payload)
    }
}

enum K1GPacket {

    // MARK: - Encode

    /// Build a complete K1G envelope from one or more segments. The
    /// returned `Data` already has `outer_len` patched to the final size
    /// and the rolling sequence byte set to `seq`.
    ///
    /// The `seg_count` field is always emitted as `actual_count + 1`. This
    /// mirrors `better-dash/tripper_app_like_nav.py` (`seg_count = len(tlvs) + 1`
    /// in `build_active_nav_packet`, and a hardcoded `00 02` in every single-segment
    /// better-dash packet constant). The real Tripper dash appears to use this byte as a
    /// sanity check — packets with the "naive" count silently drop.
    static func encode(segments: [K1GSegment], seq: UInt8) -> Data {
        var body = Data(capacity: 17 + segments.reduce(0) { $0 + 4 + $1.payload.count })

        // outer_len placeholder (2B) — patched at the end
        body.append(contentsOf: [0x00, 0x00])

        // seg_count (2B BE) = actual_count + 1 — see doc comment above.
        body.append(contentsOf: u16BE(UInt16(segments.count + 1)))

        // pad (4B)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // IC header marker (4B)
        body.append(contentsOf: K1G.icHeaderMarker)

        // K1G magic (4B)
        body.append(contentsOf: K1G.magic)

        // Rolling seq (1B)
        body.append(seq)

        // Segments — TLV each
        for seg in segments {
            body.append(seg.type)
            body.append(seg.sub)
            body.append(contentsOf: u16BE(UInt16(seg.payload.count)))
            body.append(seg.payload)
        }

        // Patch outer_len (2B BE at offset 0)
        let total = UInt16(body.count)
        body[0] = UInt8((total >> 8) & 0xFF)
        body[1] = UInt8(total & 0xFF)

        return body
    }

    // MARK: - Decode

    /// Split a wire-format K1G packet into its TLV segments. Returns an
    /// empty array if the packet is too short.
    ///
    /// **Important**: segments start at offset 8, IMMEDIATELY after the
    /// `outer_len(2) + seg_count(2) + pad(4)` header — NOT after the K1G
    /// magic. Outbound (phone → bike) packets do carry the magic + IC
    /// header + rolling seq between offsets 8 and 17, but inbound packets
    /// from the bike typically OMIT them and start the first TLV at
    /// offset 8 directly. The authoritative reference is better-dash
    /// `decode_ic_to_app_segments()` (`tripper_app_like_nav.py:506`),
    /// which slices unconditionally from offset 8.
    ///
    /// An earlier revision of this function searched for the magic
    /// (`4B 31 47 20`) before parsing segments. This worked for the
    /// outbound encode/decode round-trip but silently dropped almost
    /// every inbound packet from the real dash — including the
    /// `07 00 <128B>` RSA modulus reply — because the bike does NOT
    /// include the magic in its handshake replies. Symptom: handshake
    /// step 1 times out with "no decodable segments" on every RX line
    /// even though the modulus byte sequence is clearly present in the
    /// hex dump. See `references/k1g-wire-protocol.md`.
    nonisolated static func decode(_ data: Data) -> [K1GSegment] {
        guard data.count >= 8 else { return [] }

        // Parse from the fixed-shape header at offsets 0-7.
        let outerLen = Int(readU16BE(data, at: 0))
        let segCount = Int(readU16BE(data, at: 2))
        // pad at 4..7 ignored

        // Trust outer_len when it agrees with the buffer; otherwise fall
        // back to data.count so we don't lose tail TLVs from a slightly
        // mis-sized envelope.
        let limit = (outerLen > 0 && outerLen <= data.count) ? outerLen : data.count

        var off = 8
        var out: [K1GSegment] = []
        // Defensive cap — bike packets in the wild carry at most ~16
        // segments. seg_count is wire-format magic (often 0x0001 or
        // 0x0002 even with more TLVs), so don't trust it as a count;
        // just walk until we run out of bytes or hit a hard sanity cap.
        let maxSegments = max(segCount, 64)

        while off + 4 <= limit && out.count < maxSegments {
            let type = data[data.index(data.startIndex, offsetBy: off)]
            let sub  = data[data.index(data.startIndex, offsetBy: off + 1)]
            let segLen = Int(readU16BE(data, at: off + 2))
            off += 4
            let end = min(off + segLen, limit)
            let payload = data.subdata(in: data.index(data.startIndex, offsetBy: off)..<data.index(data.startIndex, offsetBy: end))
            out.append(K1GSegment(type: type, sub: sub, payload: payload))
            off = end
        }
        return out
    }

    // MARK: - Patch (rolling seq + outer_len refresh)

    /// Patch the rolling sequence byte in an already-encoded packet and
    /// refresh `outer_len`. Returns a new `Data` — does not mutate input.
    static func patchSeq(_ packet: Data, seq: UInt8) -> Data {
        guard let magicRange = findMagic(in: packet) else { return packet }
        var out = packet
        let seqIndex = magicRange.upperBound  // byte right after magic
        out[seqIndex] = seq
        let total = UInt16(out.count)
        out[0] = UInt8((total >> 8) & 0xFF)
        out[1] = UInt8(total & 0xFF)
        return out
    }

    // MARK: - Helpers

    private static func findMagic(in data: Data) -> Range<Int>? {
        guard data.count >= K1G.magic.count else { return nil }
        let magic = Data(K1G.magic)
        guard let r = data.range(of: magic) else { return nil }
        let lower = data.distance(from: data.startIndex, to: r.lowerBound)
        let upper = data.distance(from: data.startIndex, to: r.upperBound)
        return lower..<upper
    }

    private static func u16BE(_ v: UInt16) -> [UInt8] {
        return [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private nonisolated static func readU16BE(_ data: Data, at offset: Int) -> UInt16 {
        let hi = UInt16(data[data.index(data.startIndex, offsetBy: offset)])
        let lo = UInt16(data[data.index(data.startIndex, offsetBy: offset + 1)])
        return (hi << 8) | lo
    }
}

// MARK: - Rx counter box

/// Thread-safe `Int` box shared between the two racing tasks in the
/// handshake step1 and step3 `TaskGroup`s (see `BikeLink.runHandshake`): lets the
/// TIMEOUT task read how many packets the STREAM CONSUMER task has seen so
/// far when it's the timeout that wins the race, without either task
/// mutating a `@MainActor` property across the boundary. Same NSLock
/// pattern as `RollingSeq` below.
final class RxCountBox: @unchecked Sendable {
    // `nonisolated(unsafe)` on the storage itself, not just the accessor:
    // SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor makes stored properties
    // implicitly MainActor-isolated too (marking only the computed
    // `value` accessor `nonisolated` still leaves `_value` MainActor-
    // isolated underneath it, which is what actually broke — Xcode's
    // "Update to recommended settings" upgrade made this default
    // isolation stricter). `lock` itself doesn't need the annotation:
    // `NSLock` is already unconditionally `Sendable`, so a `let` of that
    // type is never actor-isolated in the first place — only `_value`
    // (a plain `Int`, isolated by the project default) needs opting out.
    // The NSLock is what makes concurrent access safe, not actor
    // isolation, so opting `_value` out here is correct, not a
    // workaround.
    private let lock = NSLock()
    nonisolated(unsafe) private var _value = 0

    // Written/read from the two nonisolated closures racing inside the
    // handshake step1 TaskGroup — same reasoning as the other
    // nonisolated logging (see 320b670).
    nonisolated var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

// MARK: - Rolling sequence

/// Thread-safe monotonic 0..255 counter (wraps on overflow). Mirrors
/// fake_dash/protocol.py:RollingSeq.
nonisolated final class RollingSeq: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt8

    init(start: UInt8 = 0) { self.value = start }

    /// Returns the current value and increments. Wraps at 256.
    func consume() -> UInt8 {
        lock.lock(); defer { lock.unlock() }
        let v = value
        value = value &+ 1
        return v
    }

    /// Reset the counter to `start` (default 0) for a brand-new connection
    /// episode. The better-dash authority constructs a FRESH `RollingSeq`
    /// per connection (`tripper_app_like_nav.py` `RollingSeq(args.k1g_seq_start)`
    /// at the top of `main`, and `dash_ui/bike_link.py` `RollingSeq(cfg.k1g_seq_start)`
    /// on every `connect`). The Swift port keeps a single long-lived
    /// `RollingSeq` on `BikeLink`, so it must reset explicitly at each
    /// connect attempt to mirror that "new connection → seq starts at 0"
    /// contract. A power-cycled dash resets its own K1G state machine and
    /// expects the handshake to begin from a fresh sequence; replaying a
    /// stale mid-ride seq makes it drop our initial burst.
    func reset(to start: UInt8 = 0) {
        lock.lock(); defer { lock.unlock() }
        value = start
    }
}

// MARK: - Well-known segments / packets

extension K1GPacket {

    /// Phone → bike: REQUEST_PUBKEY (request the bike's RSA pubkey).
    ///
    /// Wire form (matches `better-dash` `Q3C_E_REQUEST_AUTH`):
    /// `00 16  00 02  00 00 00 00  02 01 00 05  K1G   <seq>  08 04 00 01 01`
    ///
    /// Type byte is `0x08` (session, phone → bike), NOT `0x07` (auth, which
    /// is bike → phone only). Earlier revisions of this file used `0x07`
    /// and matched the fake_dash integration test of the time — but
    /// the real Tripper dash silently drops 0x07 from the phone side.
    static func makeRequestPubkey(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .session,
            sub: K1G.SessionSub.requestPubkey.rawValue,
            payload: Data([0x01])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: SESSION_KEY (RSA-PKCS1v1.5 ciphertext containing
    /// `ssid_bytes ‖ aes_key_bytes`).
    ///
    /// Wire form (matches `better-dash` `Q3C_D_PREFIX_HEX` + 128 B ct):
    /// `00 95  00 02  00 00 00 00  02 01 00 05  K1G   <seq>  08 00 00 80  <128 B ct>`
    static func makeSessionKey(ciphertext: Data, seq: UInt8) -> Data {
        precondition(ciphertext.count == K1G.rsaCiphertextLength,
                     "session key ciphertext must be 128 B (RSA-1024)")
        let seg = K1GSegment(
            type: .session,
            sub: K1G.SessionSub.sessionKey.rawValue,
            payload: ciphertext
        )
        return encode(segments: [seg], seq: seq)
    }

    // MARK: - Navigation projection lifecycle
    //
    // Authority: better-dash `tripper_app_like_nav.py:107-130` and the
    // `references/k1g-wire-protocol.md` "Navigation lifecycle" table.
    //
    // The dash gates the nav-video surface on these TLVs regardless of
    // whether RTP packets are arriving on UDP/5000 — without `NAV_CTX +
    // START_NAV` it never switches to the projection screen, and without
    // `PROJ_ON` latched + `PROJ_FRAME` per frame it treats the incoming UDP
    // stream as noise and keeps the home widgets visible.
    //
    // Recommended start sequence (mirrors better-dash `send_nav_mode_kick`),
    // preceded by the `0x007E` route-card burst (see `makeRouteCard`):
    //   1. `START_NAV`        — open the nav projection screen
    //   2. `NAV_CTX`          — enter nav context, then `EMPTY_LISTS`
    //                           (see `makeEmptyLists`); `AppStatus.startStreaming`
    //                           then sends one more route card
    //   3. start the RTP/H.264 stream
    //   4. `PROJ_ON`          — latch projection-live flag
    //   5. then per frame, send `PROJ_FRAME` right after each
    //      H.264 frame goes out so the dash knows a new bitmap landed
    //
    // Recommended stop sequence (as in better-dash):
    //   1. `PROJ_STOP`        — "no more bitmaps coming"
    //   2. `PROJ_OFF`         — "projection video stopped"
    //   3. tear down the RTP stream

    /// Phone → bike: NAV_CTX "enter nav context". TLV `05 2E 00 01 1E`.
    static func makeNavContext(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .navInfo,
            sub: 0x2E,
            payload: Data([0x1E])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: EMPTY_LISTS "favourite lists are empty". Five `05 2F..33
    /// 0001 00` TLVs in one envelope. Sent immediately after `NAV_CTX` as
    /// part of the nav-context handshake — better-dash `send_nav_mode_kick`
    /// always sends START_NAV, NAV_CTX and EMPTY_LISTS together, and
    /// "empty" is permanently correct for us (the app never syncs its
    /// favourites to the dash).
    ///
    /// Verified byte-for-byte against the reference's
    /// `Q3C_R_EMPTY_LISTS` constant before wiring in.
    static func makeEmptyLists(seq: UInt8) -> Data {
        let segs: [K1GSegment] = (0x2F...0x33).map { sub in
            K1GSegment(type: .navInfo, sub: UInt8(sub), payload: Data([0x00]))
        }
        return encode(segments: segs, seq: seq)
    }

    /// Phone → bike: START_NAV "begin nav projection". TLV `06 80 00 01 0B`.
    static func makeStartNav(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .status,
            sub: 0x80,
            payload: Data([0x0B])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: PROJ_ON "projection video is live". TLV `06 05 00 01 55`.
    /// Latched once when the RTP stream starts producing frames.
    static func makeProjectionOn(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .status,
            sub: 0x05,
            payload: Data([0x55])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: `0x007E` "route card" — announces a destination.
    /// This is NOT built via `encode(segments:seq:)` like the rest of this
    /// file: it's a byte-for-byte port of `better-dash`'s
    /// `build_navigation_packet()`, which patches a route TITLE into a
    /// captured, opaque template rather than composing semantic TLVs. The
    /// template's inner fields (distance/ETA/decimal-separator
    /// placeholders) are NOT meaningful defaults we control; they're
    /// whatever bytes the real dash's own nav_open_ok.pcap capture showed.
    /// Several of them are deliberately omitted, because the dash DOES
    /// render them as HUD fields — see the numbered history below.
    ///
    /// **Why this exists at all** (`references/network-transport.md` in
    /// the `royal-enfield-tripper-dash` skill, `better-dash/dash_ui/
    /// bike_link.py`'s module doc): "the dash will refuse to allocate its
    /// nav-decoder surface until the phone has ... announced a destination
    /// (0x007E route card)". Field report (8/2026): free-ride reconnects
    /// reliably got stuck on the dash's "Press the cast button on RE App!"
    /// idle screen no matter how long `sendNavStart()`'s warmup waited,
    /// while navigation-with-a-route reconnects worked — because
    /// `ActiveNavLoop.tick()` then only called `sendActiveNav` when
    /// `nav.isNavigating`, so free-ride (by design, no route) never sent
    /// ANYTHING resembling a route card. `sendActiveNav`'s TLVs happened to
    /// be close enough to unblock the decoder surface as a side effect on
    /// navigation reconnects, which is why the bug was invisible there.
    ///
    /// `title` is folded to ASCII (`dashSafe`), then truncated/null-terminated
    /// the same way the Python authority does (`rt[:60] + b"\x00"`, so max
    /// 61 bytes on the wire).
    /// `projectionOn` sets the `06 05 00 01` flag to `0x55` (on) or `0xAA`
    /// (off), mirroring `build_navigation_packet`'s `projection_on` flag — the
    /// dash reads this as part of the same packet rather than requiring a
    /// separate `PROJ_ON`/`PROJ_OFF` toggle for the route-card's own view.
    ///
    /// `includeHudFields` controls whether the nav-data TLVs are
    /// included (true = pre-z2 burst, false = 1 Hz keep-alive).
    /// `includeManeuverPlaceholders` additionally keeps the five maneuver/
    /// distance placeholders (`05 02/06/09/46/0A`); `AppStatus` leaves them
    /// out for free ride.
    ///
    /// This function does NOT reproduce the reference template verbatim, and
    /// deliberately so — three successive field reports (8/2026) were all
    /// caused by treating it as safe to replay:
    ///
    /// 1. First revision claimed the dash reads this packet only as "a
    ///    destination exists", NOT as a HUD update. Wrong: `05 02` is the
    ///    maneuver glyph, `05 08` is the ETA as ASCII ("0303"), so replaying
    ///    the full template at 1 Hz painted a turn arrow and "ETA 03:03".
    /// 2. Second revision dropped the obvious maneuver/ETA/distance group but
    ///    kept a tail labelled "formatting + opaque fields". Also wrong: that
    ///    tail is nav data too, and it collides with `sendActiveNav` on
    ///    identical addresses (`05 01` = `tlvRoadName`, so the route title
    ///    replaced "45 min to Work" with "Work" once a second; `05 0B` =
    ///    `tlvRemainingTime`; `05 55`; `05 0A`). Every affected field
    ///    flickered at 1 Hz between real value and placeholder.
    /// 3. Third: even with the keep-alive fixed, the pre-z2 BURST still
    ///    replayed the full template once per stream start, and its
    ///    placeholders for OPTIONAL fields stuck permanently — because
    ///    `sendActiveNav` wrote the secondary-maneuver group (now always
    ///    sent), ETA and remaining-time ONLY when it had real values for
    ///    them, and in free-ride never ran at all. Reported as a stuck roundabout
    ///    sub-icon (template's `05 03` = 0x34) and a stuck ETA 03:03.
    ///
    /// The rule that came out of it: this packet may only carry TLVs that
    /// `sendActiveNav` rewrites UNCONDITIONALLY. Anything optional there
    /// becomes permanent here. See the body for the per-TLV accounting.
    static func makeRouteCard(
        title: String,
        projectionOn: Bool,
        seq: UInt8,
        includeHudFields: Bool = true,
        includeManeuverPlaceholders: Bool = true
    ) -> Data {
        // Prefix: outer_len(2, placeholder) + seg_count(2, placeholder
        // 0x0011 from the captured template — recomputed as actual+1
        // below) + pad(4) + icHeaderMarker(4) + magic(4).
        var body = Data()
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x11])
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1G.icHeaderMarker)
        body.append(contentsOf: K1G.magic)

        // Rolling seq.
        body.append(seq)

        // Nav-data TLVs. ALL of these are omitted for the keep-alive form
        // (`includeHudFields == false`) — including the title, whose
        // `05 01` address is the same one `tlvRoadName` writes the HUD text
        // line to. See this function's doc for the full collision list.
        //
        // Title field: 05 01 <len_BE> <title bytes> 00 — max 60 UTF-8
        // bytes + null terminator, matching `rt = route_title.encode
        // ("utf-8")[:60]` in the Python authority.
        var navFields: [UInt8] = []
        if includeHudFields {
            var titleBytes = Array(title.dashSafe.utf8.prefix(60))
            titleBytes.append(0)
            navFields += [0x05, 0x01]
            navFields += u16BE(UInt16(titleBytes.count))
            navFields += titleBytes
            // Remainder of the captured template, from
            // `better-dash/tripper_app_like_nav.py`'s `_NAV_FULL`
            // (provenance: nav_open_ok.pcap) — MINUS the placeholders that
            // nothing in this app ever overwrites.
            //
            // Field reports (8/2026) traced a stuck roundabout sub-icon and
            // a stuck "ETA 03:03" to exactly this. `sendActiveNav` only
            // emits ETA when there IS an ETA and remaining-time when it has
            // one — and in free-ride never sends them. So any placeholder the template writes into one
            // of those optional fields is latched on the dash forever.
            //
            // Omitted, with the reason each is unfixable-by-overwrite:
            //   05 03 / 05 05 / 05 07  secondary maneuver + distance + unit
            //                          — free ride didn't call
            //                          `sendActiveNav`; template's 0x34
            //                          is the roundabout the rider saw.
            //   05 08 / 05 54          ETA + ETA format — written only when
            //                          an ETA exists; template's "0303".
            //   05 0B / 05 55          remaining time + unit — written only
            //                          when remainingSeconds is non-nil.
            //   05 0C                  never written by this app at all.
            // Kept ONLY when something will overwrite them, i.e. during
            // real navigation, where `sendActiveNav` rewrites all of them
            // unconditionally within ~1 s. In FREE-RIDE they are omitted
            // too (`includeManeuverPlaceholders == false`).
            //
            // Field report (9/2026): starting a free ride showed a maneuver
            // glyph on the dash that only disappeared some seconds later.
            // That glyph is `05 02`'s template value 0x3C below. The comment
            // here used to claim these fields were "inert in free-ride" —
            // which contradicts the paragraph above stating `sendActiveNav`
            // was never called in free-ride at all. Both could not hold: nothing
            // overwrote them, so the dash latches the placeholder exactly
            // like it latched the roundabout icon and the "ETA 03:03". It
            // cleared itself eventually only because the 1 Hz keep-alive
            // card carries no HUD fields, so the dash drops the bubble a few
            // seconds later — the same reason it looked "temporary".
            //
            // The distinction matters: during navigation these placeholders
            // are load-bearing (they reserve the fields before the first
            // `sendActiveNav` tick lands), so they must NOT be removed
            // outright — only skipped for the free-ride card.
            //   05 02 primary maneuver, 05 06 primary unit,
            //   05 09 total distance, 05 46 its unit, 05 0A decimal sep.
            if includeManeuverPlaceholders {
                navFields += [
                    0x05, 0x02, 0x00, 0x01, 0x3C,
                    0x05, 0x06, 0x00, 0x01, 0x30,
                    0x05, 0x09, 0x00, 0x02, 0x00, 0x4F,
                    0x05, 0x46, 0x00, 0x01, 0x10,
                    0x05, 0x0A, 0x00, 0x01, 0x55
                ]
            }
        }
        // Projection flags — always sent; these ARE the packet as far as
        // the keep-alive is concerned. `06 05` is the projection-on latch
        // this function's `projectionOn` argument patches; `06 0D` is the
        // decimal-notation flag (kept at the captured 0xAA).
        let projectionFlags: [UInt8] = [
            0x06, 0x05, 0x00, 0x01, projectionOn ? 0x55 : 0xAA,
            0x06, 0x0D, 0x00, 0x01, 0xAA
        ]
        // Segment count: the captured template hardcodes 0x0011 (17) for its
        // 16 segments — i.e. actual+1, the same convention `encode()` uses
        // for every other packet in this file. It must therefore be
        // RECOMPUTED rather than left at the captured constant, since we now
        // omit TLVs in three different shapes: title + 5 maneuver
        // placeholders + 2 flags (navigation burst), title + 2 flags
        // (free-ride burst), or just the 2 flags (keep-alive). Other
        // builders here note that the dash validates this byte and silently
        // drops packets whose count doesn't match, so getting it wrong fails
        // silently — it must track the `if` blocks above exactly.
        let titleSegments = includeHudFields ? 1 : 0
        let maneuverSegments = (includeHudFields && includeManeuverPlaceholders) ? 5 : 0
        let segCount = titleSegments + maneuverSegments + 2 + 1   // +1 = the actual+1 convention
        body[2] = UInt8((segCount >> 8) & 0xFF)
        body[3] = UInt8(segCount & 0xFF)

        body.append(contentsOf: navFields)
        body.append(contentsOf: projectionFlags)

        let total = UInt16(body.count)
        body[0] = UInt8((total >> 8) & 0xFF)
        body[1] = UInt8(total & 0xFF)
        return body
    }

    /// Phone → bike: PROJ_FRAME "new map bitmap was rendered this tick".
    /// TLV `05 56 00 01 55`. Send this once per encoded H.264 frame.
    static func makeProjectionFrame(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .navInfo,
            sub: 0x56,
            payload: Data([0x55])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: PROJ_STOP "no more bitmaps coming" (stop-frames).
    /// TLV `05 56 00 01 AA`.
    static func makeProjectionStop(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .navInfo,
            sub: 0x56,
            payload: Data([0xAA])
        )
        return encode(segments: [seg], seq: seq)
    }

    /// Phone → bike: PROJ_OFF "projection video stopped". TLV `06 05 00 01 AA`.
    static func makeProjectionOff(seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .status,
            sub: 0x05,
            payload: Data([0xAA])
        )
        return encode(segments: [seg], seq: seq)
    }

    // MARK: - Button / joystick events (dash → phone, UDP/2002)
    //
    // While streaming, the dash sends joystick / click events as
    // `09 00 0001 XX` segments. The phone MUST echo a `06 80 0001 XX` ack
    // back with the same trailing byte, otherwise some firmwares stop
    // sending further events. Authority: skill `k1g-wire-protocol.md`
    // "Button event → ack" table + better-dash `bike_link.py` listener.
    //
    //   09 00 0001 13  RIGHT  → echo 06 80 0001 13
    //   09 00 0001 14  LEFT   → echo 06 80 0001 14
    //   09 00 0001 15  DOWN   → echo 06 80 0001 15
    //   09 00 0001 18  CLICK  → echo 06 80 0001 18
    //   (every code in `DashButton` is acked the same way, and so is an
    //   unrecognised one: `BikeLink.handleButton`)

    /// The joystick / control inputs the Tripper sends while streaming.
    /// Raw values are the trailing byte of the `09 00 0001 XX` segment.
    ///
    /// The dash sends CONTEXT-DEPENDENT codes, not raw stick directions:
    /// the same physical left/right stick emits `0x14`/`0x13` on the map
    /// (→ zoom) but `0x0a`/`0x09` when the now-playing screen is up
    /// (→ track skip). We therefore map each code to a SEMANTIC action.
    /// Codes confirmed from on-bike captures 2026-08-11 (btn-*.jsonl):
    /// map: RIGHT 0x13 / LEFT 0x14 / DOWN 0x15 / CLICK 0x18; now-playing:
    /// prevTrack 0x0a / nextTrack 0x09; in-menu: removeWaypoint 0x20 /
    /// exitNav 0x12. Menu open + the "up" that opens it are handled on the
    /// dash locally and never reach the phone (verified: 6 s of radio
    /// silence across those presses in the capture).
    /// `playPause` 0x05 and `volumeUp` / `volumeDown` 0x06 / 0x07 (now-playing
    /// screen) came from interoperability analysis of the official app and
    /// were then seen in a bike log (TestFlight 1.2.0 build 2, 2026-12-06).
    /// Before they were mapped they were acked and dropped as unmapped.
    enum DashButton: UInt8, Equatable, Sendable {
        case right         = 0x13
        case left          = 0x14
        case down          = 0x15
        case click         = 0x18
        case prevTrack     = 0x0a
        case nextTrack     = 0x09
        case playPause     = 0x05
        // Now-playing volume up / down. Bike log 2026-12-06 (TestFlight
        // 1.2.0 build 2): the volume buttons sent these, acked as unmapped.
        case volumeUp      = 0x06
        case volumeDown    = 0x07
        case removeWaypoint = 0x20
        case exitNav       = 0x12

        /// Decode the trailing byte of a `09 00 …` button segment. Returns
        /// `nil` for any unrecognised code (older firmware quirks, the
        /// non-button `09 04`/`09 06` status bytes, etc.).
        init?(code: UInt8) {
            self.init(rawValue: code)
        }
    }

    /// Phone → bike: acknowledge a joystick / button event. `06 80 0001 XX`
    /// where `XX` is the SAME trailing byte the dash sent. Without this ack
    /// some firmwares stop emitting further button events.
    static func makeButtonAck(code: UInt8, seq: UInt8) -> Data {
        let seg = K1GSegment(
            type: .status,
            sub: 0x80,
            payload: Data([code])
        )
        return encode(segments: [seg], seq: seq)
    }


    // MARK: - Call-state notification
    //
    // Show the dash's built-in incoming-call card on the big Tripper TFT.
    // The call state goes to the dash over the SAME K1G/UDP-2000 control
    // plane we already use for nav — there is NO separate transport and NO
    // paid entitlement. (The small round Tripper Pod uses a different, BLE
    // protocol — don't confuse the two.)
    //
    // Each state change is a 2-packet burst:
    //   1. the `05 21 0001 <state>` call-state TLV
    //   2. the `05 4D 0001 32` commit/trailer suffix
    //
    // The idle value `0x32` is byte-identical to the `0521000132` tail
    // of the captured 0044 status frame (`INITIAL_BURST_HEX[8]`; our own 1 Hz
    // heartbeat does not carry it). Full
    // wire-protocol writeup + the AES caller-name
    // caveat (why we ship state-only for now) live in the skill reference
    // `references/call-notification-wire-protocol.md`.
    //
    // Caller-name card (`05 22`) is deliberately NOT implemented: the name
    // is AES-encrypted under the session key exchanged at connect, and
    // on iOS `CXCallObserver` doesn't surface the caller's name/number for
    // cellular calls anyway — so a generic state-only card is the complete
    // achievable feature here.

    /// Phone → bike call state. Raw byte is the `05 21` TLV payload.
    enum CallState: UInt8, Sendable, CaseIterable {
        case incoming = 0x0A   // ringing
        case active   = 0x14   // answered / in call
        case outgoing = 0x1E   // we dialed out
        case none     = 0x32   // idle / call ended
    }

    /// `05 21 0001 <state>` — the standalone call-state TLV. One per state
    /// change. Goes through the normal `encode()`, so `seg_count` (=2) and
    /// `outer_len` (=0x16) follow the standard single-segment envelope.
    /// Only the idle `0x32` is backed by a capture (the captured 0044
    /// tail `0521000132`); `0x0A`/`0x14`/`0x1E` have no capture.
    static func makeCallState(_ state: CallState, seq: UInt8) -> Data {
        let seg = K1GSegment(type: .navInfo, sub: 0x21, payload: Data([state.rawValue]))
        return encode(segments: [seg], seq: seq)
    }

    /// `05 4D 0001 32` — the call-state commit/trailer. Always sent
    /// immediately after the `05 21` packet, regardless of state.
    /// Constant payload `0x32`.
    static func makeCallStateCommit(seq: UInt8) -> Data {
        let seg = K1GSegment(type: .navInfo, sub: 0x4D, payload: Data([0x32]))
        return encode(segments: [seg], seq: seq)
    }

    // MARK: - Now-playing card (music source, play state, song text)
    //
    // Fills the dash's own now-playing screen. Same K1G/UDP-2000 control
    // plane and single-segment `encode()` envelope as the call state.
    //
    // PROVENANCE: these formats come from interoperability analysis of the
    // official app. NONE of them has been seen in a bike capture yet, and the
    // dash rendering them is unverified:
    //   `05 17 0001 55|AA` — music source present / none. The `AA` form IS
    //                        captured: it is packet 7 of the connect burst
    //                        (`InitialBurst`), so after every connect the dash
    //                        believes "no music source".
    //   `05 19 0001 55|AA` — playing / paused. Always preceded by `05 17 55`.
    //   `05 0D <len> album 00 title 00 artist` — song text, one byte per
    //                        character, each field at most 19 characters, no
    //                        trailing 00. "Now Playing" (album and artist
    //                        empty) when there is no title.
    //   `05 58 0001 AA`    — "no album art follows" (`55` would announce art,
    //                        which we never send), right after `05 0D`.
    // The official app's frames carry seq 00; we use the rolling seq like
    // every other `encode()` packet (unverified whether the dash cares).

    /// What the Music app is playing, as the dash's now-playing card shows it.
    struct NowPlaying: Equatable, Sendable {
        var title: String
        var artist: String
        var album: String
        var playing: Bool
    }

    /// `05 17` (music source) / `05 19` (playing) / `05 58` (album art): one
    /// flag byte, `55` = yes, `AA` = no.
    static func makeMusicFlag(sub: UInt8, _ on: Bool, seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .navInfo, sub: sub, payload: Data([on ? 0x55 : 0xAA]))], seq: seq)
    }

    /// `05 0D` song text: `album 00 title 00 artist`, each folded to dash-safe
    /// ASCII and cut to 19 characters.
    static func makeNowPlayingText(_ np: NowPlaying, seq: UInt8) -> Data {
        func field(_ s: String) -> Data { Data(String(s.dashSafe.prefix(19)).utf8) }
        let hasTitle = !np.title.dashSafe.isEmpty
        let payload: Data = field(hasTitle ? np.album : "") + Data([0x00])
            + field(hasTitle ? np.title : "Now Playing") + Data([0x00])
            + field(hasTitle ? np.artist : "")
        return encode(segments: [K1GSegment(type: .navInfo, sub: 0x0D, payload: payload)], seq: seq)
    }

    /// Packets that move the dash from `last` to `now` (`nil` = no music
    /// source, the state the connect burst leaves it in). Empty when nothing
    /// changed. A new song sends `05 17 55`, `05 0D`, `05 58 AA`; a play-state
    /// change sends `05 17 55`, `05 19`; both on the first song after connect.
    static func makeMusicUpdate(_ now: NowPlaying?, last: NowPlaying?, seq: RollingSeq) -> [Data] {
        guard now != last else { return [] }
        guard let now else { return [makeMusicFlag(sub: 0x17, false, seq: seq.consume())] }
        var out: [Data] = []
        if last.map({ ($0.title, $0.artist, $0.album) != (now.title, now.artist, now.album) }) ?? true {
            out.append(makeMusicFlag(sub: 0x17, true, seq: seq.consume()))
            out.append(makeNowPlayingText(now, seq: seq.consume()))
            out.append(makeMusicFlag(sub: 0x58, false, seq: seq.consume()))
        }
        if last?.playing != now.playing {
            out.append(makeMusicFlag(sub: 0x17, true, seq: seq.consume()))
            out.append(makeMusicFlag(sub: 0x19, now.playing, seq: seq.consume()))
        }
        return out
    }

    // MARK: - Active navigation TLVs (1 Hz during nav)
    //
    // Authority: `better-dash/tripper_app_like_nav.py` `_nav_tlv_*` builders
    // + skill `references/k1g-wire-protocol.md` "Active navigation" table.
    // All TLVs are nav-info (type 0x05) except the two trailing flags which
    // are status (type 0x06).
    //
    // Each helper here returns a SEGMENT, not a full envelope; combine them
    // through `makeActiveNav(...)` which prefixes the K1G header and computes
    // outer_len / seg_count.

    /// `05 02 0001 <code>` — primary maneuver glyph code.
    /// The full enum is now cataloged and user-verified against a
    /// Guerrilla 450 (see `docs/maneuver-glyphs/README.md`, 90 entries).
    /// Callers should pass the byte from `ManeuverKind.wireByte`; the
    /// dash renders the matching bubble glyph (turn / roundabout / U-turn
    /// / merge / exit / arrive / …). `0x5A..0xFF` hide the bubble.
    static func tlvPrimaryManeuver(_ code: UInt8) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x02, payload: Data([code]))
    }

    /// `05 04 0002 <meters_BE>` — distance to the next turn.
    static func tlvPrimaryDistance(meters: UInt16) -> K1GSegment {
        var be = meters.bigEndian
        return K1GSegment(
            type: .navInfo, sub: 0x04,
            payload: Data(bytes: &be, count: 2)
        )
    }

    /// `05 06 0001 <unit>` — unit byte for primary distance.
    /// Encoded as decimal-ASCII-digit: `10`=km/10ths, `20`=mi/10ths,
    /// `30`=metres, `50`=feet. Pass the wire byte directly (not the
    /// integer 10/20/30/50 — that would be a different value).
    static func tlvPrimaryUnit(_ wireByte: UInt8) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x06, payload: Data([wireByte]))
    }

    /// `05 03 0001 <code>` — secondary maneuver glyph, the look-ahead
    /// the dash shows when two turns are close together ("turn right,
    /// then left"). Same glyph enum as the primary maneuver (`05 02`).
    ///
    /// One byte, as in the real-phone capture (`_NAV_FULL`:
    /// `05 03 0001 34`). better-dash's field list says "2 bytes", and we
    /// used to send `<code> 00`: the dash never drew it (test-pattern
    /// photos 10/2026: a right turn with a roundabout look-ahead showed
    /// the right turn only). The stuck roundabout sub-icon of 8/2026 was
    /// traced to the 1-byte template value 0x34, so the 1-byte form shows.
    static func tlvSecondaryManeuver(code: UInt8) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x03, payload: Data([code]))
    }

    /// A map pin with a dotted trail: the ride's distance in a free ride.
    static let pinWithTrail: UInt8 = 0x40
    /// The circle with no glyph: the altitude in a free ride. The dash has no
    /// mountain, and an arrow up reads as "straight on".
    static let emptyCircle: UInt8 = 0x2B

    /// Hidden glyph: clears a look-ahead the dash still shows.
    static let noSecondaryManeuver: UInt8 = 0xFF

    /// `05 05 0002 <meters_BE>` — distance to the secondary
    /// maneuver. Same wire shape as `tlvPrimaryDistance` (2-byte BE
    /// meters). The dash uses this to render the small "in 1.2 km"
    /// chip next to the secondary chevron.
    static func tlvSecondaryDistance(meters: UInt16) -> K1GSegment {
        var be = meters.bigEndian
        return K1GSegment(
            type: .navInfo, sub: 0x05,
            payload: Data(bytes: &be, count: 2)
        )
    }

    /// `05 07 0001 <unit>` — unit byte for secondary
    /// distance. Same decimal-ASCII encoding as `tlvPrimaryUnit`
    /// (`0x10`/`0x20`/`0x30`/`0x50`).
    static func tlvSecondaryUnit(_ wireByte: UInt8) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x07, payload: Data([wireByte]))
    }

    /// `05 09 0002 <meters_BE>` — total distance remaining.
    static func tlvTotalDistance(meters: UInt16) -> K1GSegment {
        var be = meters.bigEndian
        return K1GSegment(
            type: .navInfo, sub: 0x09,
            payload: Data(bytes: &be, count: 2)
        )
    }

    /// `05 46 0001 <unit>` — unit byte for total distance.
    static func tlvTotalDistanceUnit(_ wireByte: UInt8) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x46, payload: Data([wireByte]))
    }

    /// `05 0A 0001 <55|AA>` — decimal separator.
    /// `useComma=true` → `0xAA` (","), `false` → `0x55` (".").
    static func tlvDecimalSeparator(useComma: Bool) -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x0A,
                   payload: Data([useComma ? 0xAA : 0x55]))
    }

    /// `05 08 0004 <ascii_HHMM>` — ETA as 4 ASCII bytes, e.g.
    /// "18:32" → `31 38 33 32`. Caller passes a Date; we format in the
    /// device's local timezone as 4 ASCII digits HHMM, zero-padded.
    ///
    /// `is24Hour` picks the hour convention of the string we BUILD (real-bike
    /// ground truth, Martin 8/2026): the dash formats ETA per its OWN clock
    /// menu and there is no wire flag we can drive (`tlvEtaFormat` is pinned —
    /// see below), so to match the OEM app we format the value itself.
    ///   * 24-hour → hour as-is: 14:33 → "1433" → dash shows `14:33`.
    ///   * 12-hour → hour % 12 (noon/midnight → 12): 14:33 → "0233" → dash
    ///     shows `02:33` (no AM/PM — the dash font has no meridiem glyph,
    ///     matching the observed OEM "humpácky" render).
    /// Minutes are always the real minutes, zero-padded. The hour is kept
    /// 2-digit zero-padded because the wire field is a fixed 4-digit HHMM
    /// block (better-dash `_NAV_FULL` = "0303"); the dash draws the colon.
    static func tlvEta(date: Date, is24Hour: Bool = true, calendar: Calendar = .current) -> K1GSegment {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let h24 = comps.hour ?? 0
        let m = comps.minute ?? 0
        let h: Int
        if is24Hour {
            h = h24
        } else {
            let mod = h24 % 12
            h = mod == 0 ? 12 : mod
        }
        let s = String(format: "%02d%02d", h, m)
        return K1GSegment(type: .navInfo, sub: 0x08,
                          payload: Data(s.utf8))
    }

    /// `05 54 0001 <byte>` — ETA format flag.
    ///
    /// **Always `0x30`.** This is the only value the real dash is known to
    /// accept: it is what the real-phone capture `_NAV_FULL` in better-dash
    /// carries (`05 54 0001 30`, road "Taille de Mas du Gr", ETA "0303"),
    /// and the byte lives in the decimal-ASCII-digit family (same encoding
    /// as the unit bytes: `0x30` = "0"), NOT the `0x55`/`0xAA`
    /// separator-flag family.
    ///
    /// History of this byte, both field-confirmed by Martin:
    ///   * `0x55`/`0xAA` (borrowed from the decimal-SEPARATOR flag) made the
    ///     dash drop the whole ETA block → blank ETA (the original 6/2026
    ///     bug). Fixed to `0x30` for 24h.
    ///   * `0x31` for 12-hour was an UNVERIFIED guess (inferred from the
    ///     digit encoding, no 12h pcap). On a 6/2026 ride Martin set the dash
    ///     to 12-hour and the ETA went BLANK — same failure mode: the dash
    ///     rejects `0x31` and drops the ETA block. So `0x31` is confirmed
    ///     WRONG, not merely unconfirmed.
    ///
    /// We therefore send `0x30` unconditionally. The 12/24-hour convention is
    /// applied to the `0x08` ETA payload itself instead (see `tlvEta`'s
    /// `is24Hour`). Learning a genuine 12-hour flag is blocked on a real
    /// 12h-mode capture of the OEM app (or a HW bisection) — we will NOT ship
    /// another blind guess to the dash. `is24Hour` is retained in the
    /// signature for call-site compatibility but no longer changes the byte.
    static func tlvEtaFormat(is24Hour: Bool) -> K1GSegment {
        _ = is24Hour  // intentionally ignored — see doc comment (0x31 blanks the dash)
        return K1GSegment(type: .navInfo, sub: 0x54,
                          payload: Data([0x30]))
    }

    /// `05 0B 0006 <ascii_DDHHMM>` — remaining travel time, 6 ASCII
    /// bytes, e.g. 1 day 23 h 45 m → "012345".
    static func tlvRemainingTime(seconds: TimeInterval) -> K1GSegment {
        let total = max(0, Int(seconds.rounded()))
        let days = (total / 86_400) % 100
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let s = String(format: "%02d%02d%02d", days, hours, minutes)
        return K1GSegment(type: .navInfo, sub: 0x0B,
                          payload: Data(s.utf8))
    }

    /// `05 55 0001 20` — remaining-time unit byte. Always 0x20
    /// per the skill, but the dash also accepts the absence of this TLV.
    static func tlvRemainingUnit() -> K1GSegment {
        K1GSegment(type: .navInfo, sub: 0x55, payload: Data([0x20]))
    }

    /// `05 01 <len> <ascii+0x00>` — current road name. Folded to
    /// plain ASCII first (`dashSafe`) because the dash font can't render
    /// diacritics — a Czech name like "Nižbor" arrives as mojibake and
    /// heavier ones ("Křivoklát") can make the firmware drop the field
    /// entirely (Martin, 8/2026). Then truncated to 60 bytes UTF-8 + null
    /// terminator to match the Python authority.
    static func tlvRoadName(_ name: String) -> K1GSegment {
        var bytes = Array(name.dashSafe.utf8.prefix(60))
        bytes.append(0)
        return K1GSegment(type: .navInfo, sub: 0x01,
                          payload: Data(bytes))
    }

    /// `06 05 0001 <55|AA>` — projection ON flag (mirror of
    /// the standalone `PROJ_ON` / `PROJ_OFF` latches).
    static func tlvProjectionFlag(on: Bool) -> K1GSegment {
        K1GSegment(type: .status, sub: 0x05,
                   payload: Data([on ? 0x55 : 0xAA]))
    }

    /// `06 0D 0001 <55|AA>` — decimal-notation flag.
    /// `on=true` (`0x55`) tells the dash to format distances with the
    /// decimal separator. The Python authority defaults to OFF so that
    /// whole-metre values like "500 m" render as integers.
    static func tlvDecimalFlag(on: Bool) -> K1GSegment {
        K1GSegment(type: .status, sub: 0x0D,
                   payload: Data([on ? 0x55 : 0xAA]))
    }

    /// Phone → bike: active-navigation status packet, sent at ~1 Hz while
    /// the rider is following a route, and in a free ride. Mirrors
    /// `better-dash` `build_active_nav_packet` but exposes more optional
    /// TLVs (ETA + remaining time + road name + ETA format) so the dash
    /// can render its full nav bubble.
    ///
    /// Caller passes any subset of optional fields. `primaryDistanceMeters`,
    /// `primaryUnit`, `totalDistanceMeters`, `totalDistanceUnit` and
    /// `useCommaDecimal` have no default; `primaryManeuver` (0x0B),
    /// `projectionOn` and `decimalFmtOn` do. The look-ahead group is always sent
    /// (hidden when there is none), so the minimum packet is 11 TLVs.
    /// Order of TLVs is fixed and follows the real-phone capture.
    static func makeActiveNav(
        seq: UInt8,
        primaryManeuver: UInt8 = 0x0B,
        primaryDistanceMeters: UInt16,
        primaryUnit: UInt8,
        secondaryManeuver: UInt8? = nil,
        secondaryDistanceMeters: UInt16? = nil,
        secondaryUnit: UInt8? = nil,
        totalDistanceMeters: UInt16,
        totalDistanceUnit: UInt8,
        useCommaDecimal: Bool,
        projectionOn: Bool = true,
        decimalFmtOn: Bool = false,
        roadName: String? = nil,
        eta: Date? = nil,
        is24Hour: Bool = true,
        remainingSeconds: TimeInterval? = nil
    ) -> Data {
        var segs: [K1GSegment] = []
        if let rn = roadName, !rn.isEmpty {
            segs.append(tlvRoadName(rn))
        }
        // Primary and secondary (look-ahead) interleaved per field —
        // maneuver, distance, unit — the order of the real-phone capture
        // `_NAV_FULL` (05 02, 05 03, [05 04], 05 05, 05 06, 05 07). The dash
        // pairs fields by position (see 08→54 and 09→46 below).
        //
        // The look-ahead goes in EVERY packet: the dash latches the last
        // value it got (the stuck roundabout sub-icon, 8/2026), so one that
        // ends must be overwritten. With none, send the hidden glyph
        // `noSecondaryManeuver` (0x5A..0xFF hide the primary bubble).
        // ponytail: that 0xFF hides only the look-ahead is inferred from
        // the primary slot; a ride confirms it.
        let secondary: (code: UInt8, dist: UInt16, unit: UInt8) = {
            if let code = secondaryManeuver, let dist = secondaryDistanceMeters, let unit = secondaryUnit {
                return (code, dist, unit)
            }
            return (noSecondaryManeuver, 0, primaryUnit)
        }()
        segs.append(tlvPrimaryManeuver(primaryManeuver))
        segs.append(tlvSecondaryManeuver(code: secondary.code))
        segs.append(tlvPrimaryDistance(meters: primaryDistanceMeters))
        segs.append(tlvSecondaryDistance(meters: secondary.dist))
        segs.append(tlvPrimaryUnit(primaryUnit))
        segs.append(tlvSecondaryUnit(secondary.unit))
        if let eta = eta {
            segs.append(tlvEta(date: eta, is24Hour: is24Hour))
            // ETA format flag MUST immediately follow the ETA value —
            // the dash reads the 0x54 flag to interpret the 0x08 HH:MM
            // payload, and drops a "dangling" ETA whose format flag
            // arrives later in the chain. Matches the better-dash
            // nav-packet field order (08 → 54), NOT a trailing flag block.
            segs.append(tlvEtaFormat(is24Hour: is24Hour))
        }
        segs.append(tlvTotalDistance(meters: totalDistanceMeters))
        // Total-distance unit MUST immediately follow the total-distance
        // value, for the same reason: the dash pairs 0x09 (value) with
        // 0x46 (unit) positionally and hides the remaining-distance field
        // when the unit doesn't arrive right after. The old order pushed
        // 0x46 to the end of the chain (after the decimal separator and
        // remaining-time block), so the dash never rendered total
        // distance OR ETA. Authority: better-dash nav-packet order (09 → 46).
        segs.append(tlvTotalDistanceUnit(totalDistanceUnit))
        segs.append(tlvDecimalSeparator(useComma: useCommaDecimal))
        if let secs = remainingSeconds {
            segs.append(tlvRemainingTime(seconds: secs))
            segs.append(tlvRemainingUnit())
        }
        segs.append(tlvProjectionFlag(on: projectionOn))
        segs.append(tlvDecimalFlag(on: decimalFmtOn))
        return encode(segments: segs, seq: seq)
    }
}

// MARK: - Status / heartbeat / metadata builders (raw bytes)
//
// The 1 Hz status frames. The 0044 is pinned by the real-phone capture in
// `better-dash/tripper_app_like_nav.py`; the 0030 follows better-dash
// `build_metadata_0030_e` and the dash accepts it on our rides.
// They DON'T go through `encode()` because the `seg_count` field is fixed
// (e.g. `0x000A` for the 0044
// heartbeat) rather than computed from segment count — the real dash
// validates this exact byte and drops packets where it doesn't match.

extension K1GPacket {

    /// Music volume bucket TLV (mute + 10 levels). Maps a 0..1 ratio to
    /// the same `054C 0001 1X` byte the stock app sends.
    nonisolated static func musicVolumeTLV(ratio0to1: Double) -> [UInt8] {
        if ratio0to1 <= 0.0 {
            return [0x05, 0x4C, 0x00, 0x01, 0x10] // mute baseline
        }
        let idx = max(0, min(9, Int(ratio0to1 * 10.0)))
        return [0x05, 0x4C, 0x00, 0x01, UInt8(0x11 + idx)]
    }

    /// Alarm volume bucket TLV (mute + 10 levels). `051B 0001 1X`.
    nonisolated static func alarmVolumeTLV(ratio0to1: Double) -> [UInt8] {
        if ratio0to1 <= 0.0 {
            return [0x05, 0x1B, 0x00, 0x01, 0x10] // mute baseline
        }
        let idx = max(0, min(9, Int(ratio0to1 * 10.0)))
        return [0x05, 0x1B, 0x00, 0x01, UInt8(0x11 + idx)]
    }

    /// 0044 heartbeat (1 Hz). Phone → bike,
    /// reports baseline hardware status: cell signal, engine temp, GPS on,
    /// battery, charging, music + alarm volumes, current nav distance.
    ///
    /// Note: `seg_count = 0x000A` (= 10) is hardcoded — copied from the
    /// captured 0044 and kept fixed; don't recompute it.
    nonisolated static func makeHeartbeat0044(
        seq: UInt8,
        fixedTempC: Int = 20,
        cellSignal0to255: Int = 160,
        batteryPct0to100: Int = 80,
        gpsOn: Bool = true,
        charging: Bool = false,
        signalPresent: Bool = true,
        musicRatio0to1: Double = 0.3,
        navDistanceRounded: Int = 0,
        alarmRatio0to1: Double = 0.3
    ) -> Data {
        var body = Data(capacity: 64)

        // Hardcoded header: outer_len placeholder | seg_count=10 | pad | marker | K1G  | seq
        //
        // `seg_count = 0x000A` is a CONSTANT copied verbatim from the
        // captured 0044 and kept fixed; the dash accepts it with the TLVs
        // we send (field-tested). So adding/removing a TLV here does NOT
        // change this byte. (The captured 0044 carries 10 TLVs: no `06 10`
        // engine temp, plus the idle `05 21`/`05 4D` tail. We send 9: we add
        // `06 10`, and the call-state pair lives on its own burst, so our
        // real TLV count differs — intentionally — from this byte.)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1G.icHeaderMarker)
        body.append(contentsOf: K1G.magic)
        body.append(seq)

        // 06 08 00 01 <cell>     — cell signal strength (0-255 analog bars)
        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(cellSignal0to255 & 0xFF)])
        // 06 10 00 01 <temp+40>  — engine temperature
        body.append(contentsOf: [0x06, 0x10, 0x00, 0x01, UInt8((fixedTempC + 40) & 0xFF)])
        // 06 03 00 01 <55|AA>    — GPS on
        body.append(contentsOf: [0x06, 0x03, 0x00, 0x01, gpsOn ? 0x55 : 0xAA])
        // 06 04 00 01 <batt+100> — battery capacity. OEM payload is
        //                          (level + 100); dash subtracts 100 to get %.
        body.append(contentsOf: [0x06, 0x04, 0x00, 0x01, UInt8((batteryPct0to100 + 100) & 0xFF)])
        // 06 0F 00 01 <55|AA>    — charging flag
        body.append(contentsOf: [0x06, 0x0F, 0x00, 0x01, charging ? 0x55 : 0xAA])
        // 06 01 00 01 <01|00>    — mobile signal PRESENT. A
        //                          binary present/absent flag, NOT a bar
        //                          count. Byte-verified
        //                          against the captured 0044 (`06 01 0001 01`).
        body.append(contentsOf: [0x06, 0x01, 0x00, 0x01, signalPresent ? 0x01 : 0x00])
        // music bucket
        body.append(contentsOf: musicVolumeTLV(ratio0to1: musicRatio0to1))
        // 05 2D 00 02 <distance:u16BE>
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02,
                                 UInt8((navDistanceRounded >> 8) & 0xFF),
                                 UInt8(navDistanceRounded & 0xFF)])
        // alarm bucket
        body.append(contentsOf: alarmVolumeTLV(ratio0to1: alarmRatio0to1))

        // Patch outer_len
        let total = UInt16(body.count)
        body[0] = UInt8((total >> 8) & 0xFF)
        body[1] = UInt8(total & 0xFF)
        return body
    }

    /// 0030 metadata (1 Hz). Phone → bike,
    /// trimmed status update sent alongside the 0044 heartbeat: cell
    /// signal, volumes, nav distance. `seg_count = 0x0006` hardcoded.
    nonisolated static func makeMetadata0030(
        seq: UInt8,
        cellSignal0to255: Int = 160,
        musicRatio0to1: Double = 0.3,
        navDistanceRounded: Int = 0,
        alarmRatio0to1: Double = 0.3
    ) -> Data {
        var body = Data(capacity: 48)

        body.append(contentsOf: [0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1G.icHeaderMarker)
        body.append(contentsOf: K1G.magic)
        body.append(seq)

        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(cellSignal0to255 & 0xFF)])
        body.append(contentsOf: musicVolumeTLV(ratio0to1: musicRatio0to1))
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02,
                                 UInt8((navDistanceRounded >> 8) & 0xFF),
                                 UInt8(navDistanceRounded & 0xFF)])
        body.append(contentsOf: alarmVolumeTLV(ratio0to1: alarmRatio0to1))

        let total = UInt16(body.count)
        body[0] = UInt8((total >> 8) & 0xFF)
        body[1] = UInt8(total & 0xFF)
        return body
    }

    /// Hostname identity announce (`0021` packet). Phone → bike,
    /// sent once in the initial burst so the dash can label the device on
    /// its pairing screen.
    static func makeHostnameAnnounce(hostname: String) -> Data {
        let raw = Array(hostname.utf8.prefix(200))
        var body = Data(capacity: 24 + raw.count)

        // Header: 0021 0002 0000 0000  02 01 00 05  K1G
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1G.icHeaderMarker)
        body.append(contentsOf: K1G.magic)

        // Tail: 01 06 0B 00 <len+1> <hostname bytes> 00
        body.append(contentsOf: [0x01, 0x06, 0x0B, 0x00, UInt8(raw.count + 1)])
        body.append(contentsOf: raw)
        body.append(0x00)

        let total = UInt16(body.count)
        body[0] = UInt8((total >> 8) & 0xFF)
        body[1] = UInt8(total & 0xFF)
        return body
    }
}

// MARK: - Initial burst

/// Captured 9-packet burst the real Tripper app sends immediately on
/// connecting. The dash uses this exact sequence as
/// a discovery + capabilities handshake — if any are missing or out of
/// order it won't transition out of the "Connected to <phone>" pairing
/// state and the RSA handshake never completes.
///
/// Source: `better-dash/tripper_app_like_nav.py:INITIAL_BURST_HEX`.
/// Packet 1 is REQUEST_PUBKEY (`makeRequestPubkey`). Packet 2 is the hostname
/// announce. Packets 3-7 are capability ACKs (packet 3 carries the live
/// set-clock TLV, see `makePacket3SetClock`) (`02060600…` /
/// `055700`/`0556`/`0605`/`0517` families). Packet 8 is a fixed init
/// hint (`08 0A 02 …`). Packet 9 is the initial 0044 status frame.
enum InitialBurst {

    /// Build the 9-packet sequence ready to send (in order; only packet 1
    /// consumes a byte from `seq`, the rest carry fixed captured sequence
    /// bytes). Pause between sends is the
    /// caller's responsibility (better-dash `--burst-pause` defaults to 20 ms).
    static func packets(hostname: String, fixedTempC: Int, seq: RollingSeq) -> [Data] {
        let p1 = K1GPacket.makeRequestPubkey(seq: seq.consume())

        let p2 = K1GPacket.makeHostnameAnnounce(hostname: hostname)
        // p2 doesn't carry a K1G seq byte (no rolling counter in 0021),
        // so we don't patch one in.

        // Packets 3-7: capability ACK templates, captured verbatim. Each
        // already has its own embedded seq byte (02, 03, 04, 05, 06) which
        // we leave alone — the dash treats these as a fixed greeting.
        //
        // Packet 3 carries the **wall-clock set-time TLV** (06/06, 3 B):
        //   - byte 0: hour   (binary, 0..23)
        //   - byte 1: minute (binary, 0..59)
        //   - byte 2: second (binary, 0..59)
        //
        // Decoding history (the captured byte triplet was misinterpreted
        // **twice**, leading to two failed fixes before this one):
        //   1. better-dash captured `0E 33 34` from the stock Android app
        //      and inlined it verbatim. We replayed it on every connect.
        //   2. First fix (commit a632150, 2026-06-21) assumed ASCII for
        //      the minute bytes (`HH '5' '2'`) and parsed `0E 33 34` as
        //      "14:34". Field test at 20:08 sent `14 30 38` ('0','8')
        //      and the dash latched onto **20:48** — proving the byte
        //      isn't ASCII but raw binary (0x30 == 48 dec).
        //   3. This fix: write minutes/seconds as plain binary. Re-reading
        //      the original capture under that decoder yields 14:51:52,
        //      which matches the field observation of 14:51 / 14:52.
        //
        // The dash unconditionally adopts this value as its own RTC and
        // then free-runs forward — that's why the stock RE app keeps the
        // clock right (it sends the real HH:MM:SS here) and any captured
        // replay freezes our clock at the capture moment plus drift.
        let p3 = Self.makePacket3SetClock(now: Date())
        let p4 = Self.hexToData("0016000200000000020100054b314720030557000155")
        let p5 = Self.hexToData("0016000200000000020100054b3147200405560001aa")
        let p6 = Self.hexToData("0016000200000000020100054b3147200506050001aa")
        let p7 = Self.hexToData("0016000200000000020100054b3147200605170001aa")

        // Packet 8: init hint (08 0A 02 … aa 55 …). Carries seq 0x08
        // in the template.
        let p8 = Self.hexToData("001d000200000000020100054b314720080a020008aa55000000000000")

        // Packet 9: initial 0044 status frame — verbatim from
        // `better-dash/tripper_app_like_nav.py:INITIAL_BURST_HEX[8]`. This
        // is the EXACT byte sequence the Android Tripper app emits in the
        // pairing burst and the real dash silently drops anything else.
        //
        // Critically different from a `makeHeartbeat0044` payload:
        //   - 10 TLVs, no `06 10` engine-temp TLV (`makeHeartbeat0044`
        //     sends 9, including `06 10`)
        //   - TLV order: 06 08, 06 03, 06 04, 06 0F, 06 01, 05 4C,
        //                05 2D, 05 1B, 05 21, 05 4D
        //   - `seg_count = 0x000A` matches the actual TLV count
        //
        // Earlier revisions reused `makeHeartbeat0044` + tail TLVs, which
        // produced an 11-TLV / 73 B packet with `seg_count=10`. The real
        // dash treats that as malformed, never replies to packet #1 (REQUEST_PUBKEY),
        // and the phone times out with "missing modulus or exponent". The
        // emulator (fake_dash) doesn't validate seg_count so the bug only
        // shows up against real hardware. See SKILL pitfall "Initial burst
        // p9 must be verbatim, NOT generated".
        let p9 = Self.hexToData(
            "0044000a00000000020100054b3147200906080001ff060300015506040001a2" +
            "060f0001aa0601000101054c000113052d00020000051b0001190521000132054d000132"
        )
        // fixedTempC is intentionally unused for the initial burst — engine
        // temp shows up only in the 1 Hz heartbeat ticks (makeHeartbeat0044
        // sends it under `06 10`), not the pairing handshake.
        _ = fixedTempC

        return [p1, p2, p3, p4, p5, p6, p7, p8, p9]
    }

    private static func hexToData(_ hex: String) -> Data {
        var out = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                out.append(byte)
            }
            idx = next
        }
        return out
    }

    /// Build initial-burst packet 3 with the live wall-clock baked into
    /// the 06/06 set-clock TLV. Layout matches the captured Android app
    /// byte-for-byte except the three payload bytes are derived from
    /// `now` (interpreted in the user's current calendar/time-zone):
    ///
    ///   24 B total:  00 18  00 02  00 00 00 00  02 01 00 05
    ///                4B 31 47 20  02  06 06 00 03  HH MM SS
    ///
    /// All three payload bytes are **plain binary** in the range 0…59
    /// (hour 0…23). Field-verified by sending `14 30 38` (hour=20, min
    /// as ASCII '0','8') and watching the dash latch on to 20:48 instead
    /// of 20:08 — `0x30 = 48 dec`, proving the dash treats the byte as
    /// raw binary, not ASCII.
    ///
    /// The dash adopts this value as its RTC the moment it receives the
    /// pairing burst; sending stale captured bytes (`0E 33 34` decodes
    /// to 14:51:52 under the corrected reader) is exactly what caused
    /// Bug 3 — the "fixed wrong time after pair" symptom.
    static func makePacket3SetClock(now: Date) -> Data {
        let calendar = Calendar.current
        let hour = UInt8(calendar.component(.hour, from: now) & 0xFF)
        let minute = UInt8(calendar.component(.minute, from: now) & 0xFF)
        let second = UInt8(calendar.component(.second, from: now) & 0xFF)
        return makePacket3SetClock(hour: hour, minute: minute, second: second)
    }

    /// Same as `makePacket3SetClock(now:)` but takes the clock bytes
    /// directly (the `now:` variant delegates here).
    static func makePacket3SetClock(hour: UInt8, minute: UInt8, second: UInt8) -> Data {
        var p = Data(capacity: 24)
        // Header + K1G magic + seq 0x02 (matches the captured greeting).
        p.append(contentsOf: [
            0x00, 0x18,                   // outer length = 24
            0x00, 0x02,                   // seg_count = 2 (TLV + tail trio)
            0x00, 0x00, 0x00, 0x00,       // reserved
            0x02, 0x01, 0x00, 0x05,       // const tail
            0x4B, 0x31, 0x47, 0x20,       // "K1G "
            0x02                          // seq byte (greeting slot 3)
        ])
        // 06/06 set-clock TLV — 3 byte payload (hour, minute, second all binary).
        p.append(contentsOf: [0x06, 0x06, 0x00, 0x03])
        p.append(hour)
        p.append(minute)
        p.append(second)
        return p
    }
}
