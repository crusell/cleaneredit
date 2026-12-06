#!/usr/bin/env python3
"""Module docstring."""
import os
from typing import List

CONSTANT = 3.14

@decorator
def walk(path: str, depth: int = 0) -> List[str]:
    # comment
    if depth > 10 and not path:
        return []
    return [f"{path}/{name}" for name in os.listdir(path)]

class Tree(object):
    def __init__(self):
        self.nodes = None
        print(True, r"\d+")
