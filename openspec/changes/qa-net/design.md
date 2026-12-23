## Context

A buffer pair is about 2 MiB, so the NAS (512 MB, 32-bit addresses) cannot give each connection its own. The pool is shared, and what matters is how long a client can keep a buffer and how many.

## Decisions

1. **Keep short messages out of the pool.** A request of up to 4 KiB arrives in the connection's own read buffer before a shared one is taken; that is every request but a large WRITE or a long compound. A reply of up to 4 KiB leaves from the worker's stack after the shared buffer is given back. A bulk READ is such a reply, since `sendfile` sends the file's bytes. A client that sleeps in the middle of a read then holds nothing of anyone else's, and needs no timeout.
2. **Limit by progress, not by duration.** A 1 MiB WRITE over poor Wi-Fi may take a minute. The limit is 10 s without one byte while a buffer is held. TCP's sixth retry in a row comes after 6 to 13 s, so a link that loses that much is as good as gone, and with NFSv4.1 sessions a client that reconnects repeats its requests safely. The limit is the socket's own SO_RCVTIMEO and SO_SNDTIMEO, which cost no system call per read. They time calls and not bytes, so a reply that was partly taken is given up after 20 to 30 s.
3. **Always leave one for the others.** A connection may hold all buffers but two, an address all but one. The first keeps a client's other mounts alive, the second everyone else. With `BARGE_BUFFERS` 1 there is nothing to leave, and only the time limit holds.
4. **WORKERS + 2 buffers by default.** With WORKERS buffers, leaving two would let only half the workers of a connection wait for the disk at the same time, which is what they are for. More would not help: the limits above, not the count, protect the others.
5. **Buffers go out in the order they were asked for,** past waiters that are at their limit, so that two busy clients cannot starve a third.
6. **Keepalive after 5 minutes, then 4 probes 30 s apart.** This is longer than a lease (90 s), so a dead client's state has expired by then, and the probes cost an idle Mac nothing worth counting.

## Risks / Trade-offs

- **A client that stops for more than 10 s in the middle of a large WRITE is cut off.** It reconnects and sends the WRITE again.
- **A trickle of bytes keeps a buffer.** The limits per connection and per address still hold.
- **Several addresses that stall at once** can hold every buffer until the time limit.
