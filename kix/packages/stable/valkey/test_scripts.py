"""Tests for scripts/lib.sh against a stand-in for valkey-cli.

Run: python3 -m unittest discover -s kix/packages/stable/valkey
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

LIB = Path(__file__).parent / "scripts" / "lib.sh"
DOMAIN = "valkey-headless.cache.svc.cluster.local"

# Prints the file named after the host and the command, for the command in the
# arguments or for each on stdin. A host without a folder does not answer.
VALKEY_CLI = """#!/bin/sh
host=localhost
while [ $# -gt 0 ]; do
    case "$1" in
    -h) host=$2; shift 2 ;;
    -p) shift 2 ;;
    *) break ;;
    esac
done
[ -d "$REPLIES/$host" ] || exit 1
if [ $# -gt 0 ]; then echo "$*"; else cat; fi |
    while read -r command; do cat "$REPLIES/$host/$command" 2>/dev/null; done
"""


def pod(n):
    return f"valkey-{n}.{DOMAIN}"


def entry(**fields):
    lines = []
    for key, value in fields.items():
        lines += [key.replace("_", "-"), str(value)]
    return "\n".join(lines) + "\n"


class Scripts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        (self.tmp / "replies").mkdir()
        (self.tmp / "bin").mkdir()
        cli = self.tmp / "bin" / "valkey-cli"
        cli.write_text(VALKEY_CLI)
        cli.chmod(0o755)

    def reply(self, host, command, text):
        folder = self.tmp / "replies" / host
        folder.mkdir(exist_ok=True)
        (folder / command).write_text(text)

    def sentinel(self, host, epoch, primary, down=False, replicas=(), sentinels=()):
        """Let the Sentinel on `host` answer that pod `primary` is the primary."""
        self.reply(
            host,
            "SENTINEL PRIMARY primary",
            entry(
                name="primary",
                ip=pod(primary),
                flags="s_down,o_down,master,disconnected" if down else "master",
                config_epoch=epoch,
            ),
        )
        self.reply(
            host,
            "SENTINEL GET-PRIMARY-ADDR-BY-NAME primary",
            f"{pod(primary)}\n6379\n",
        )
        self.reply(host, "SENTINEL REPLICAS primary", "".join(replicas))
        self.reply(host, "SENTINEL SENTINELS primary", "".join(sentinels))

    def run_lib(self, code, ordinal=2, replicas=3):
        env = {
            "PATH": f"{self.tmp / 'bin'}:{os.environ['PATH']}",
            "REPLIES": str(self.tmp / "replies"),
            "POD_NAME": f"valkey-{ordinal}",
            "HEADLESS_FQDN": DOMAIN,
            "VALKEY_REPLICAS": str(replicas),
            "VALKEY_PORT": "6379",
            "SENTINEL_PORT": "26379",
            "PRIMARY_SET": "primary",
            "VALKEY_PASSWORD": "password",
        }
        script = f". {LIB}\nSTATE={self.tmp}/state\nsleep() {{ :; }}\n{code}"
        return subprocess.run(
            ["sh", "-c", script], env=env, capture_output=True, text=True
        )

    def saved(self, epoch, primary):
        (self.tmp / "state").write_text(
            f"sentinel monitor primary {pod(primary)} 6379 2\n"
            f"sentinel config-epoch primary {epoch}\n"
        )

    def primary(self, **kwargs):
        return self.run_lib("find_primary", **kwargs).stdout.strip()


class FindPrimary(Scripts):
    def test_first_start_takes_pod_0(self):
        self.assertEqual(self.primary(), f"0 {pod(0)} 6379")

    def test_newest_answer_wins(self):
        self.sentinel(pod(0), 3, 1)
        self.sentinel(pod(1), 4, 0)
        self.assertEqual(self.primary(), f"4 {pod(0)} 6379")

    def test_epochs_are_numbers(self):
        self.sentinel(pod(0), 9, 1)
        self.sentinel(pod(1), 10, 0)
        self.assertEqual(self.primary(), f"10 {pod(0)} 6379")

    def test_saved_state_without_an_answer(self):
        self.saved(7, 1)
        self.assertEqual(self.primary(), f"7 {pod(1)} 6379")

    def test_saved_state_newer_than_the_answers(self):
        self.saved(7, 1)
        self.sentinel(pod(0), 6, 2)
        self.assertEqual(self.primary(), f"7 {pod(1)} 6379")

    def test_saved_primary_gone_after_a_scale_down(self):
        self.saved(7, 4)
        self.assertEqual(self.primary(), f"0 {pod(0)} 6379")


class Joined(Scripts):
    def setUp(self):
        super().setUp()
        self.reply("localhost", "INFO server", "# Server\r\nrun_id:new\r\n")
        self.sentinel("localhost", 1, 0)
        self.reply(pod(0), "PING", "PONG\n")

    def replica(self, run_id="new", link="ok", primary=0):
        return entry(
            name=pod(2),
            ip=pod(2),
            runid=run_id,
            flags="slave",
            master_link_status=link,
            master_host=pod(primary),
        )

    def peers(self, replica, sentinel=True, down=False):
        seen = [entry(name="id", ip=pod(2), flags="sentinel")] if sentinel else []
        for n in (0, 1):
            self.sentinel(pod(n), 1, 0, down, [replica], seen)

    def joined(self):
        return self.run_lib("joined").returncode == 0

    def test_in_sync(self):
        self.peers(self.replica())
        self.assertTrue(self.joined())

    def test_not_in_sync(self):
        self.peers(self.replica(link="err"))
        self.assertFalse(self.joined())

    def test_reported_before_the_restart(self):
        self.peers(self.replica(run_id="old"))
        self.assertFalse(self.joined())

    def test_replica_of_another_pod(self):
        self.peers(self.replica(primary=1))
        self.assertFalse(self.joined())

    def test_sentinel_not_known_to_its_peers(self):
        self.peers(self.replica(), sentinel=False)
        self.assertFalse(self.joined())

    def test_primary_down(self):
        self.peers(self.replica(link="err"), down=True)
        self.assertTrue(self.joined())

    def test_a_failover_runs(self):
        self.peers(self.replica(link="err"))
        for n in (0, 1):
            path = self.tmp / "replies" / pod(n) / "SENTINEL PRIMARY primary"
            path.write_text(
                path.read_text().replace(
                    "master\n", "master,failover_in_progress,coordinated_failover\n"
                )
            )
        self.assertFalse(self.joined())

    def test_no_other_sentinel_answers(self):
        self.assertTrue(self.joined())

    def test_primary_has_another_password(self):
        self.peers(self.replica(link="err"))
        self.reply(pod(0), "PING", "NOAUTH Authentication required.\n")
        self.assertTrue(self.joined())


class HandedOver(Scripts):
    def handed_over(self):
        return self.run_lib("handed_over").returncode == 0

    def test_everybody_knows(self):
        for host in ("localhost", pod(0), pod(1)):
            self.sentinel(host, 2, 0)
        self.assertTrue(self.handed_over())

    def test_one_sentinel_names_the_old_primary(self):
        self.sentinel("localhost", 2, 0)
        self.sentinel(pod(0), 2, 0)
        self.sentinel(pod(1), 1, 2)
        self.assertFalse(self.handed_over())

    def test_still_the_primary(self):
        for host in ("localhost", pod(0), pod(1)):
            self.sentinel(host, 1, 2)
        self.assertFalse(self.handed_over())

    def test_a_pod_that_does_not_answer(self):
        self.sentinel("localhost", 2, 0)
        self.sentinel(pod(0), 2, 0)
        self.assertTrue(self.handed_over())


if __name__ == "__main__":
    unittest.main()
