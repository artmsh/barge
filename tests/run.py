#!/usr/bin/env python3
"""Runs the unittest modules (test_*.py) of a directory in several processes, one test at a time in each.

  tests/run.py [-j N] [--timeout S] [--slowest N] DIR [NAME...]

NAME picks tests as unittest does (test_data, test_data.ReadPath, test_data.ReadPath.test_sendfile). The last line is
"N passed; M skipped; 0 failed." with exit 0. Exit 1 also when a module does not load, when no test ran (none found,
or all skipped), and when the time is up, which ends the tests still at work and what they started. A test whose
method has the attribute "first" starts before the others: a long one that starts last makes the run that much longer.
"""
import argparse, collections, concurrent.futures, io, multiprocessing, os, signal, sys, time, unittest


def tests(suite):
    for t in suite: yield from tests(t) if isinstance(t, unittest.TestSuite) else [t]


def ready(directory):
    """A process of the pool: a group of its own, so that it can be ended with the servers it started."""
    os.setpgrp()
    sys.path.insert(0, directory)


def run(name):
    """One test: its seconds, whether it passed, why it was skipped, and what failed."""
    start = time.monotonic()
    result = unittest.TextTestRunner(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromName(name))
    wrong = [('FAIL', *x) for x in result.failures] + [('ERROR', *x) for x in result.errors] + [
        ('FAIL', t, 'expected to fail, and passed\n') for t in result.unexpectedSuccesses]
    skips = [reason for _, reason in result.skipped]
    return time.monotonic() - start, result.wasSuccessful(), skips if len(skips) >= result.testsRun else [], [
        f'{"=" * 70}\n{kind}: {test}\n{"-" * 70}\n{text}' for kind, test, text in wrong]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('-j', type=int, default=os.cpu_count())
    p.add_argument('--timeout', type=float, default=600)
    p.add_argument('--slowest', type=int, default=0)
    p.add_argument('dir')
    p.add_argument('names', nargs='*')
    a = p.parse_args()
    start, directory = time.monotonic(), os.path.abspath(a.dir)
    sys.path.insert(0, directory)
    loader = unittest.TestLoader()
    found = list(tests(loader.loadTestsFromNames(a.names) if a.names else loader.discover(directory)))
    for e in loader.errors: print(e)
    found.sort(key=lambda t: not getattr(getattr(t, t._testMethodName, None), 'first', False))
    names = [] if loader.errors else [t.id() for t in found]
    passed, skipped, failed, took = 0, collections.Counter(), len(loader.errors), {}
    pool = concurrent.futures.ProcessPoolExecutor(a.j, multiprocessing.get_context('spawn'), ready, [directory])
    runs = {pool.submit(run, n): n for n in names}
    try:
        for f in concurrent.futures.as_completed(runs, a.timeout):
            took[runs[f]], ok, skips, wrong = f.result()
            for text in wrong: print(text, flush=True)
            if not ok: failed += 1
            elif skips: skipped[skips[0]] += 1
            else: passed += 1
    except (TimeoutError, concurrent.futures.BrokenExecutor) as e:
        failed += 1
        print(f'run.py: {f"not done after {a.timeout:g} s" if isinstance(e, TimeoutError) else "a test process died"}:',
              ', '.join(n for f, n in runs.items() if n not in took and (f.running() or f.done())))
    finally:
        if len(took) < len(names):
            for c in multiprocessing.active_children():
                try: os.killpg(c.pid, signal.SIGKILL)
                except ProcessLookupError: pass
        pool.shutdown(cancel_futures=True)
    for n in sorted(took, key=took.get, reverse=True)[:a.slowest]: print(f'{took[n]:6.1f} s  {n}')
    for reason, n in skipped.most_common(): print(f'skipped {n}: {reason}')
    if not passed and not failed: print(f'run.py: no test of {a.dir} ran'); failed = 1
    print(f'run.py: {len(took)} tests in {time.monotonic() - start:.1f} s, {a.j} at once')
    print(f'{passed} passed; {skipped.total()} skipped; {failed} failed.', flush=True)
    return 1 if failed else 0


if __name__ == '__main__': sys.exit(main())
