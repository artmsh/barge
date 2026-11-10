# A wire core shared with tender

barge is the server and [tender](https://github.com/artmsh/tender) the read-only client. Each wrote its own copy of the same wire layer: XDR, ONC RPC framing and AUTH_SYS, and the NFSv4 numbers (operations, statuses, attributes, file types, flags). barge also needs the client half of RPC, because a CB_COMPOUND recall is a call barge makes and a reply it parses (`delegations.zig`: `encodeRecall`, `callbackReply`). Neither side can test its copy against the other, and the copies have already drifted. tender's `statusName` names 10008 `badtype` (it is NFS4ERR_DELAY; BADTYPE is 10007), 10036 `req_too_big` (BADXDR; REQ_TOO_BIG is 10065), and 10037 `rep_too_big` (LOCKS_HELD; REP_TOO_BIG is 10066). Nothing on tender's side knows 10008 as DELAY either, so a status that RFC 8881 §15.1.1.3 says to retry after a wait reaches the caller as a generic `NfsError`.

This note started as research: what overlaps, what should move into a shared module, and in what order. Step 1 has since landed in both. [keel](https://github.com/artmsh/keel) holds the numbers, generated from the RFCs' XDR, barge's `protocol.zig` and `attributes.zig` take theirs from it, and so does tender's `client.zig`. The table below describes the copies as they were before that.

## What overlaps

| Piece | barge | tender | How they differ |
|---|---|---|---|
| XDR reader | `src/xdr.zig` `Reader{buf, pos}`, `error.Truncated` | `src/xdr.zig` `Reader{data, pos}`, `error.ShortReply` | Same semantics under different names |
| XDR writer | Fixed buffer with `hole`, `patch`, `room`/`advance` (READ data lands in place), `error.NoSpace` | `ArrayList` over an allocator, `patch` | barge must bound every reply by `ca_maxresponsesize` (§2.10.6.4); tender grows |
| Record marking | `rpc.readRecord` (several fragments), `writeRecord` | Inline in `begin`/`send`/`receive`, one fragment only (`error.Fragmented`) | RFC 5531 §11 allows several fragments; tender refuses them |
| RPC header | `parseCall`, `accepted`, `denied`; call header in `encodeRecall`; reply parsing in `callbackReply` | `begin` writes the call header; `receive` parses the reply | barge needs both directions, tender only the client one |
| AUTH_SYS | `parseCred`; written by hand in `encodeRecall` | `writeCredential` | Same body: stamp, machine name, uid, gid, gids |
| Operations | `protocol.Op`, every 4.1 and 4.2 operation | `Op`, the 14 it sends | A subset |
| Statuses | `protocol.Status`, about 80 values | `statusName`, 30 numbers, three wrong | tender has no enum |
| Attributes | Bit numbers inside `attributes.zig` (`value`, `readSettable`) | `Attr`, 13 constants | The same numbers, in two places |
| fattr4 and nfstime4 | Encode (`write`, `value`, `nfstime`); decode the settable ones | Decode (`readAttrs`, `readTime`) | Inverse halves of one codec |
| ftype4 | Written inside `attributes.zig` | `Kind` enum | |
| Sessions and slots | Reply cache per slot (server) | Next sequence id per slot (client) | Different state: not shared |

About 450 lines on the two sides are the same layer: in barge, `xdr.zig`, `rpc.zig`, most of `protocol.zig` and the numbers in `attributes.zig`; in tender, `xdr.zig` and about 270 lines of `client.zig`. The line count matters less than having one table of numbers and an encoder and a decoder that can be tested against each other.

## What a shared module holds

A third package, which could be called `keel` (the part both boats share), holds only code with no state and no I/O policy:

1. **Numbers.** `Op`, `Status` with a name for every value, attribute numbers, `ftype4`, and the EXCHANGE_ID, CREATE_SESSION, SEQUENCE status and BIND_CONN_TO_SESSION flags. These are pure declarations, so moving them carries no risk, and doing so fixes tender's names by construction.
2. **XDR.** One `Reader`. The writer is the real design question, and Zig 0.17.1's `std.Io.Writer` probably answers it. `Writer.fixed(buf)` gives barge a bounded buffer whose overflow is a write error, `Writer.Allocating` gives tender a growing one, and both keep what was written in `buffered()`, so `patch` and `hole` can work on that slice. An XDR writer over `*std.Io.Writer` would serve both sides. Check `writableSliceGreedy` and `advance` against barge's zero-copy READ before committing to this.
3. **ONC RPC.** Record marking in both directions (several fragments on read), call and reply headers, and AUTH_NONE and AUTH_SYS. barge's callback client and tender's client then share one call encoder and one reply decoder.
4. **fattr4.** A table of attribute number, XDR type and field, with a bitmap reader and writer, an encoder (barge's GETATTR and READDIR) and a decoder (tender's, and barge's SETATTR). A round-trip test then checks barge's encoder against tender's decoder in one `zig build test`.

These stay where they are: transports and threads, sessions and slot caches, opens, locks, delegations and recovery (barge), and batching, timeouts and the C ABI (tender).

## Constraints

- **Toolchain and targets.** Both pin Zig 0.17.1 (tender allows 0.17.0). The module has to build for macOS aarch64, the NAS (`arm-linux-musleabi`, `generic+v7a`) and tender's 32-bit Tizen ARM, which has no 64-bit atomics (tender `bcdf271`). Code with no state needs no atomics.
- **Provenance.** barge's CI binds the NAS artifact to a commit (`tools/ci`). barge must therefore take the module by `.url` and `.hash` in a new `build.zig.zon`, never by `.path`, so that the hash pins it and the CI checkout can fetch it. tender's README already shows the `.path` form for local development.
- **Tutorial.** nas-nfs-server-zig builds XDR and RPC by hand in its first parts, and branch `part-13` keeps those trees self-contained. Only `main` would depend on the module. glance Part 6 and vitrine Part 3 pin their own tender commit.
- **Error sets.** barge maps `error.NoSpace` to REP_TOO_BIG and REP_TOO_BIG_TO_CACHE (`compound.zig`), and tender maps short reads to `ShortReply`. The shared reader and writer need one error set that both can map from.

## Order

1. Create the package with the numbers, port tender to it (which fixes the status names), then barge. Each step is a rename with no change on the wire, so the existing tests and tender's `scripts/smoke.sh` against barge prove it. Done for both (barge `2fdb5db`, tender `6b4b121`): every name barge used kept its number, and tender's three status names are right. One answer changed on purpose: barge's own `Op` stopped at CLONE, so GETXATTR to REMOVEXATTR (72-75) were OP_ILLEGAL. keel names them, and barge now answers NFS4ERR_NOTSUPP, as RFC 8276 §8.4 asks of a server that knows them. barge pins keel as `git+https://github.com/artmsh/keel.git#<commit>`. Zig 0.17.1 hashes an archive tarball without its top directory, but caches it with that directory still in place, so a build from the cache then fails with a hash mismatch.
2. Move the XDR reader, then the writer once the `std.Io.Writer` question is settled with barge's READ path measured on the NAS (Part 5's 111 MB/s must hold).
3. Move RPC framing, then fattr4 with the round-trip test.
4. In barge's CI, run tender's smoke test against the freshly built barge, so a server change that breaks the reference client fails before it reaches the NAS.
