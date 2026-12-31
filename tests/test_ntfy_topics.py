#!/usr/bin/env python3
"""
The topics table in docs/stacks/core.md against the topics this repository
publishes to — standard library only, no network.

A subscription to a topic nobody writes to gives no error: it is simply quiet.
Until December 2026 the table named one topic and the flows wrote to another,
and a laptop set up from the table followed silence for weeks.
"""

import glob
import os
import re
import unittest

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read(*parts):
    with open(os.path.join(BASE, *parts), encoding="utf-8") as f:
        return f.read()


def published():
    topics = set()
    for path in glob.glob(os.path.join(BASE, "workflows", "*.json")):
        text = read(path)
        # In the address, or in the body posted to the bare address.
        topics |= set(re.findall(r"http://ntfy(?::\d+)?/([a-z][a-z-]*)", text))
        if re.search(r'http://ntfy(?::\d+)?/?"', text):
            topics |= set(re.findall(r"\btopic: *'([a-z-]+)'", text))
    for path in glob.glob(os.path.join(BASE, "host", "*")) + glob.glob(os.path.join(BASE, "scripts", "*.py")):
        topics |= set(re.findall(r"http://127\.0\.0\.1:8091/([a-z][a-z-]*)", read(path)))
    # Written by others, and named in the configuration both sides share.
    topics |= set(re.findall(r"^KG_NTFY_TOPIC=(\S+)", read(".env.example"), re.M))
    topics |= set(re.findall(r'"STUDIO_NTFY_TOPIC", "([a-z-]+)"', read("scripts", "studio_genomes.py")))
    return topics


class Topics(unittest.TestCase):

    def test_the_table_names_the_topics_that_are_written_to(self):
        section = read("docs", "stacks", "core.md").split("| Topic | Who publishes |")[1].split("\n\n")[0]
        table = set(re.findall(r"^\| `([a-z-]+)` \|", section, re.M))
        self.assertGreaterEqual(len(published()), 5, "topics not found: has a format changed?")
        self.assertEqual(table, published())


if __name__ == "__main__":
    unittest.main()
