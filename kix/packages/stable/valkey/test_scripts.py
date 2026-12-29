"""Tests for scripts/lib.sh against a stand-in for valkey-cli.

Run: python3 -m unittest discover -s kix/packages/stable/valkey
"""

import hashlib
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
        (self.tmp / "valkey.conf").touch()
        script = (
            f". {LIB}\nSTATE={self.tmp}/state\nCONF={self.tmp}/valkey.conf\n"
            f"sleep() {{ :; }}\n{code}"
        )
        return subprocess.run(
            ["sh", "-c", script], env=env, capture_output=True, text=True
        )

    def saved(self, epoch, primary):
        (self.tmp / "state").write_text(
            f"sentinel monitor primary {pod(primary)} 6379 2\n"
            f"sentinel config-epoch primary {epoch}\n"
        )

    def primary(self, **kwargs):
        return self.run_lib("ask_sentinels | newest_primary", **kwargs).stdout.strip()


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


class Majority(Scripts):
    def majority(self, **kwargs):
        code = 'is_majority "$(ask_sentinels)"'
        return self.run_lib(code, **kwargs).returncode == 0

    def test_nobody_answers(self):
        self.assertFalse(self.majority())

    def test_one_of_three(self):
        self.sentinel(pod(0), 3, 0)
        self.assertFalse(self.majority())

    def test_two_of_three(self):
        self.sentinel(pod(0), 3, 0)
        self.sentinel(pod(1), 4, 2)
        self.assertTrue(self.majority())

    def test_two_of_four(self):
        self.sentinel(pod(0), 3, 0)
        self.sentinel(pod(1), 4, 2)
        self.assertFalse(self.majority(replicas=4))


class SettledPrimary(Scripts):
    """What pod 0, the primary until it stopped, has to start as."""

    def peers(self, *replicas, epoch=3, primary=0, sdown=5000):
        for n in (1, 2):
            self.sentinel(pod(n), epoch, primary, True, replicas)
            path = self.tmp / "replies" / pod(n) / "SENTINEL PRIMARY primary"
            with path.open("a") as reply:
                reply.write(entry(s_down_time=sdown, down_after_milliseconds=3000))

    def replica(self, n=1, flags="slave", priority=100, link_down=5000):
        return entry(
            name=pod(n),
            ip=pod(n),
            flags=flags,
            master_link_down_time=link_down,
            slave_priority=priority,
        )

    def settled(self, ordinal=0):
        return self.run_lib("settled_primary", ordinal=ordinal).stdout.strip()

    def test_a_replica_can_take_over(self):
        self.peers(self.replica(1, priority=0), self.replica(2))
        self.assertEqual(self.settled(), "")

    def test_a_replica_took_over(self):
        self.peers(self.replica(0, "s_down,slave"), epoch=4, primary=2)
        self.assertEqual(self.settled(), f"4 {pod(2)} 6379")

    def test_all_pods_were_stopped(self):
        self.peers(self.replica(1, priority=0), self.replica(2, priority=0))
        self.assertEqual(self.settled(), f"3 {pod(0)} 6379")

    def test_the_replicas_are_down(self):
        down = "s_down,slave,disconnected"
        self.peers(self.replica(1, down), self.replica(2, "slave,disconnected"))
        self.assertEqual(self.settled(), f"3 {pod(0)} 6379")

    def test_the_replicas_lost_the_primary_long_before(self):
        self.peers(self.replica(link_down=35001))
        self.assertEqual(self.settled(), f"3 {pod(0)} 6379")
        self.peers(self.replica(link_down=35000))
        self.assertEqual(self.settled(), "")

    def test_a_replica_does_not_wait(self):
        self.peers(self.replica(1), self.replica(2))
        self.assertEqual(self.settled(ordinal=2), f"3 {pod(0)} 6379")

    def test_too_few_answers(self):
        self.sentinel(pod(1), 3, 1)
        self.assertEqual(self.settled(), "")


class AllowPromotion(Scripts):
    def test_a_sentinel_counts_the_primary_as_down(self):
        self.sentinel(pod(0), 1, 0)
        self.assertTrue(self.allow("role:slave", "master_link_status:up"))
        self.sentinel(pod(1), 1, 0, down=True)
        self.assertFalse(self.allow("role:slave", "master_link_status:up"))

    def allow(self, *lines):
        self.reply("localhost", "CONFIG SET replica-priority 100", "OK\n")
        self.reply("localhost", "INFO replication", "\r\n".join(lines) + "\r\n")
        # Waiting ends the test instead of asking again.
        return self.run_lib("sleep() { exit 1; }\nallow_promotion").returncode == 0

    def test_in_sync(self):
        self.assertTrue(self.allow("role:slave", "master_link_status:up"))

    def test_primary(self):
        self.assertTrue(self.allow("role:master"))

    def test_not_in_sync(self):
        self.assertFalse(self.allow("role:slave", "master_link_status:down"))


class Joined(Scripts):
    def setUp(self):
        super().setUp()
        self.reply("localhost", "INFO server", "# Server\r\nrun_id:new\r\n")
        self.sentinel("localhost", 1, 0)
        self.reply(pod(0), "PING", "PONG\n")

    def replica(self, run_id="new", link="ok", primary=0, priority=100):
        return entry(
            name=pod(2),
            ip=pod(2),
            runid=run_id,
            flags="slave",
            master_link_status=link,
            master_host=pod(primary),
            slave_priority=priority,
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

    def test_may_not_be_promoted_yet(self):
        self.peers(self.replica(priority=0))
        self.assertFalse(self.joined())

    def test_configured_priority(self):
        (self.tmp / "valkey.conf").write_text("replica-priority 20\n")
        self.peers(self.replica(priority=20))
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


class PasswordRules(Scripts):
    # The hashes as `sha256sum` prints them for "password" and "new 'y$".
    FIRST = "#" + hashlib.sha256(b"password").hexdigest()
    SECOND = "#" + hashlib.sha256(b"new 'y$").hexdigest()

    def rules(self, setup):
        return self.run_lib(f'{setup}\npassword_rules "$VALKEY_PASSWORD"').stdout

    def test_one_password(self):
        self.assertEqual(self.rules(":"), f"{self.FIRST} ")

    def test_a_second_one(self):
        rules = self.rules('SECOND_PASSWORD="new \'y\\$"')
        self.assertEqual(rules, f"{self.FIRST} {self.SECOND} ")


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


class PeerHosts(Scripts):
    """The /etc/hosts that gives Sentinel the addresses of the other pods."""

    def setUp(self):
        super().setUp()
        (self.tmp / "dns").mkdir()
        self.hosts = self.tmp / "hosts"
        self.hosts.touch()
        getent = self.tmp / "bin" / "getent"
        getent.write_text(
            '#!/bin/sh\n[ "$1 $2 $3" = "-s hosts:dns ahosts" ] || exit 1\n'
            f'cat "{self.tmp}/dns/$4" 2>/dev/null\n'
        )
        getent.chmod(0o755)

    def dns(self, n, *addresses):
        (self.tmp / "dns" / pod(n)).write_text(
            "".join(f"{a}  STREAM {pod(n)}\n{a}  DGRAM\n" for a in addresses)
        )

    def write(self):
        result = self.run_lib(
            f'HOSTS={self.hosts}\nPOD_IP=10.0.0.2\nwrite_hosts "$(peer_hosts)"'
        )
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        return {
            line.split()[1]: line.split()[0]
            for line in self.hosts.read_text().splitlines()
            if line.split()[1:]
        }

    def test_every_pod_has_its_address(self):
        self.dns(0, "10.0.0.10")
        self.dns(1, "10.0.0.11", "10.0.0.99")
        self.dns(2, "10.0.0.77")
        names = self.write()
        self.assertEqual(names[pod(0)], "10.0.0.10")
        self.assertEqual(names[pod(1)], "10.0.0.11")
        self.assertEqual(names[pod(2)], "10.0.0.2")

    def test_a_replaced_pod_has_its_new_address(self):
        self.dns(0, "10.0.0.10")
        self.write()
        self.dns(0, "10.0.0.20")
        self.assertEqual(self.write()[pod(0)], "10.0.0.20")

    def test_a_failed_lookup_keeps_the_address(self):
        self.dns(0, "10.0.0.10")
        self.write()
        (self.tmp / "dns" / pod(0)).unlink()
        self.assertEqual(self.write()[pod(0)], "10.0.0.10")

    def test_a_pod_never_seen_is_left_to_dns(self):
        self.assertNotIn(pod(0), self.write())

    def test_a_shorter_text_leaves_nothing_of_the_longer_one(self):
        self.run_lib(f'HOSTS={self.hosts}; write_hosts "$(printf "1 a\\n2 b\\n3 c")"')
        size = self.hosts.stat().st_size
        self.run_lib(f'HOSTS={self.hosts}; write_hosts "1 a"')
        self.assertEqual(self.hosts.read_text().split("#")[0], "1 a\n")
        self.assertEqual(self.hosts.read_text().split("#")[1].strip(), "")
        self.assertEqual(self.hosts.stat().st_size, size)

    def test_the_probe_sees_that_the_rounds_stopped(self):
        followed = self.tmp / "followed"
        check = f"FOLLOWED={followed}; peers_followed"
        self.assertNotEqual(self.run_lib(check).returncode, 0)
        followed.touch()
        self.assertEqual(self.run_lib(check).returncode, 0)
        old = followed.stat().st_mtime - 61
        os.utime(followed, (old, old))
        self.assertNotEqual(self.run_lib(check).returncode, 0)


class LivenessProbe(unittest.TestCase):
    def test_only_a_server_that_does_not_answer_fails(self):
        for reply, alive in [
            ("PONG", True),
            ("LOADING Valkey is loading the dataset in memory", True),
            ("MASTERDOWN Link with MASTER is down", True),
            ("MISCONF Errors writing to the AOF file: No space left on device", True),
            (
                "Could not connect to Valkey at 127.0.0.1:6379: Connection refused",
                False,
            ),
        ]:
            with self.subTest(reply), tempfile.TemporaryDirectory() as folder:
                cli = Path(folder) / "valkey-cli"
                cli.write_text(f"#!/bin/sh\necho '{reply}'\n")
                cli.chmod(0o755)
                # The probe reads lib.sh from the path in the image.
                probe = Path(folder) / "probe.sh"
                probe.write_text(
                    (LIB.parent / "probe.sh")
                    .read_text()
                    .replace("/opt/valkey/lib.sh", "/dev/null")
                )
                done = subprocess.run(
                    ["sh", str(probe), "liveness"],
                    env={
                        "PATH": f"{folder}:{os.environ['PATH']}",
                        "VALKEY_PORT": "6379",
                        "WAITING": f"{folder}/waiting",
                    },
                    capture_output=True,
                )
                self.assertEqual(done.returncode == 0, alive)


if __name__ == "__main__":
    unittest.main()
