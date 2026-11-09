#!/usr/bin/env python3
"""Measure per-compound latency; use a disposable server with operation logging.

Usage: latency.py ADDRESS PORT
Compare record-write counts in the server log after this stateless workload.
"""
import sys
import time
from acceptance import Client, word, hyper

host, port = sys.argv[1], int(sys.argv[2])
for run in range(4):
    times = []
    begin = time.perf_counter()
    c = Client(host, port)
    times.append((time.perf_counter()-begin)*1000)
    for operation in (c.exchange,c.create,c.complete):
        begin = time.perf_counter(); operation()
        times.append((time.perf_counter()-begin)*1000)
    print('connect/exchange/create/complete ms:', ' '.join(f'{n:.2f}' for n in times), flush=True)
    c.close()
