# SPDX-License-Identifier: MIT
"""Read Steam's text KeyValues files."""
import re

TOKEN = re.compile(r'//[^\n]*|"((?:[^"\\]|\\.)*)"|([{}])')


def parse(text):
    tokens = [(match[1], match[2]) for match in TOKEN.finditer(text)
              if match[1] is not None or match[2] is not None]

    def block(index, nested=False):
        result = {}
        while index < len(tokens):
            key, brace = tokens[index]
            if brace == '}' and nested:
                return result, index + 1
            if key is None or index + 1 == len(tokens):
                raise ValueError("Invalid Steam KeyValues entry")
            value, brace = tokens[index + 1]
            if brace == '{':
                value, index = block(index + 2, nested=True)
            elif value is not None:
                index += 2
            else:
                raise ValueError("Invalid Steam KeyValues value")
            result[key] = value
        if nested:
            raise ValueError("Unclosed Steam KeyValues block")
        return result, index

    return block(0)[0]


def dump(node, depth=0):
    tab = '\t' * depth
    lines = []
    for key, value in node.items():
        if isinstance(value, dict):
            lines.extend([f'{tab}"{key}"', f'{tab}{{', *dump(value, depth + 1), f'{tab}}}'])
        else:
            lines.append(f'{tab}"{key}"\t\t"{value}"')
    return lines


def child(node, key):
    for name, value in node.items():
        if name.lower() == key.lower() and isinstance(value, dict):
            return value
    node[key] = {}
    return node[key]
