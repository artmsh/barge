"""Linux clients at work while barge, the network and the server's own programs get in the way: HX-11 in docs/qa/scenarios.md.

    tools/vm/run.py DIR 'BARGE=/host/... TMPDIR=/ext4 python3 -m unittest discover -s /host/.../tests/kernel'"""
import os, socket, sys, unittest
from chaos import Chaos


def setUpModule():
    if sys.platform != 'linux' or os.geteuid() or socket.gethostname() != 'barge-vm':
        raise unittest.SkipTest('kernel mounts only in the throwaway guest (tools/vm)')


class ChaosRun(unittest.TestCase):
    def test_chaos(self):
        """HX-11: seed 1 of chaos.py, every fault."""
        c = Chaos(1, seconds=15)
        gaps = c.run()
        self.assertGreater(sum(f.get('operations', 0) for f in c.notes.values()), 200, c.notes)
        if gaps: self.fail('\n'.join([*gaps, str(c.notes)]))


if __name__ == '__main__': unittest.main()
