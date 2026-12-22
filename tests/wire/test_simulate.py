"""A few fixed seeds of simulate.py, clean but for the gaps it names in AVOID; hunt with simulate.py --seeds N."""
import concurrent.futures, os, unittest
import simulate

RUNS = [('state', 1, 200), ('data', 1, 200), ('recovery', 1, 40), ('recovery', 2, 40)]


class Simulate(unittest.TestCase):
    def test_seeds(self):
        """HX-15: random operations of three clients, restarts and local changes, each step checked against a model of the RFC."""
        with concurrent.futures.ThreadPoolExecutor(min(len(RUNS), os.cpu_count())) as pool:
            runs = [pool.submit(simulate.play, profile, seed=seed, count=count) for profile, seed, count in RUNS]
            for (profile, seed, count), run in zip(RUNS, runs):
                with self.subTest(profile, seed=seed):
                    steps, gap = run.result()
                    if gap: self.fail(f'{gap}\nstep {len(steps)}: {steps[-1] if steps else None}\n'
                                      f'{os.path.relpath(simulate.__file__)} --profile {profile} --seed {seed} --steps {count} shrinks it')


if __name__ == '__main__':
    unittest.main()
