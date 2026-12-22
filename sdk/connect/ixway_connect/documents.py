"""Small preserving editors. Parse before/after; refuse unsupported TOML edits.

JSONC edits use source spans, retaining comments and all unrelated bytes. TOML
only edits single-line root scalars and appends an owned provider table; it
refuses an existing table instead of attempting a lossy general serialization.
YAML (no parser in the standard library) is edited line-wise in a restricted
block layout; anything outside that layout is refused, never rewritten.
"""

import json
import re
import tomllib

from . import ConnectError

_YAML_KEY = re.compile(r"([A-Za-z0-9_][A-Za-z0-9_.-]*)[ \t]*:(?:[ \t]+(.*?))?[ \t]*$")


def _yaml_inline(raw):
    return raw if raw and not raw.startswith("#") else None


class YamlDocument:
    """Block-style YAML whose root is a mapping of plain keys.

    Values Connect writes are JSON scalars or JSON flow collections, which
    YAML 1.2 (and PyYAML) read as the same values. Editing is limited to a
    root key's single-line value, one child of a root block mapping, or
    prepending one item to a root block sequence. Existing bytes, comments
    and ordering are otherwise retained.
    """

    def __init__(self, text, label="YAML"):
        self.text = text or ""
        self.label = label
        self.lines = self.text.splitlines(keepends=True)
        self.roots = {}
        current, seen_content = None, False
        for index, line in enumerate(self.lines):
            body = line.rstrip("\r\n")
            stripped = body.strip()
            if re.match(r"^ *\t", body):
                self._refuse("tab indentation")
            if not stripped or stripped.startswith("#"):
                continue
            if stripped == "---" and not seen_content and body == stripped:
                continue
            seen_content = True
            if body[0] == " " or (
                body[0] == "-" and current and self.roots[current][1] is None
            ):
                if current is None:
                    self._refuse("indented content before the first key")
                continue
            match = _YAML_KEY.fullmatch(body)
            if not match:
                self._refuse("a root layout other than plain block keys")
            if match[1] in self.roots:
                self._refuse(f"a duplicate {match[1]} key")
            current = match[1]
            self.roots[current] = (index, _yaml_inline(match[2]))

    def _refuse(self, reason):
        raise ConnectError(
            f"{self.label} uses {reason}; edit it manually or simplify it before connecting."
        )

    def _block(self, key):
        start = self.roots[key][0]
        later = [i for i, _ in self.roots.values() if i > start]
        end = min(later) if later else len(self.lines)
        return [
            i
            for i in range(start + 1, end)
            if self.lines[i].strip() and not self.lines[i].strip().startswith("#")
        ]

    def _indent(self, index):
        line = self.lines[index]
        return len(line) - len(line.lstrip(" "))

    def _replace(self, index, new_lines):
        ending = "\r\n" if self.lines[index].endswith("\r\n") else "\n"
        lines = list(self.lines)
        lines[index : index + 1] = [line + ending for line in new_lines]
        return YamlDocument("".join(lines), self.label)

    def _insert_after(self, index, line):
        lines = list(self.lines)
        if lines[index][-1:] != "\n":
            lines[index] += "\n"
        lines.insert(index + 1, line + "\n")
        return YamlDocument("".join(lines), self.label)

    def _append(self, new_lines):
        text = self.text
        if text and not text.endswith("\n"):
            text += "\n"
        return YamlDocument(text + "".join(line + "\n" for line in new_lines), self.label)

    def value(self, key):
        """The raw single-line value of a root key (None if absent or a block)."""
        return self.roots[key][1] if key in self.roots else None

    def child(self, key, child):
        """The raw single-line value of a root mapping's child, if present."""
        block = self._block(key) if key in self.roots else []
        indent = self._indent(block[0]) if block else 0
        for index in block:
            if self._indent(index) != indent:
                continue
            match = _YAML_KEY.fullmatch(self.lines[index].rstrip("\r\n")[indent:])
            if match and match[1] == child:
                return _yaml_inline(match[2]) or ""
        return None

    def set(self, key, value):
        encoded = f"{key}: {json.dumps(value, ensure_ascii=True)}"
        if key not in self.roots:
            return self._append([encoded])
        if self._block(key):
            self._refuse(f"a multi-line {key} value")
        return self._replace(self.roots[key][0], [encoded])

    def set_child(self, key, child, value):
        encoded = f"{child}: {json.dumps(value, ensure_ascii=True)}"
        if key not in self.roots:
            return self._append([f"{key}:", "  " + encoded])
        start, inline = self.roots[key]
        if inline is not None:
            if inline not in ("{}", "null", "~"):
                self._refuse(f"an inline {key} value")
            return self._replace(start, [f"{key}:", "  " + encoded])
        block = self._block(key)
        if not block:
            return self._insert_after(start, "  " + encoded)
        indent = self._indent(block[0])
        for position, index in enumerate(block):
            depth = self._indent(index)
            if depth < indent:
                self._refuse(f"an irregular {key} indentation")
            if depth != indent:
                continue
            match = _YAML_KEY.fullmatch(self.lines[index].rstrip("\r\n")[indent:])
            if not match:
                self._refuse(f"a {key} section that is not a block mapping")
            if match[1] != child:
                continue
            following = block[position + 1 : position + 2]
            if not _yaml_inline(match[2]) or (
                following and self._indent(following[0]) > indent
            ):
                self._refuse(f"a multi-line {key}.{child} value")
            return self._replace(index, [" " * indent + encoded])
        return self._insert_after(start, " " * indent + encoded)

    def prepend_item(self, key, value):
        encoded = "- " + json.dumps(value, ensure_ascii=True)
        if key not in self.roots:
            return self._append([f"{key}:", "  " + encoded])
        start, inline = self.roots[key]
        if inline is not None:
            if inline not in ("[]", "null", "~"):
                self._refuse(f"an inline {key} value")
            return self._replace(start, [f"{key}:", "  " + encoded])
        block = self._block(key)
        if not block:
            return self._insert_after(start, "  " + encoded)
        if not self.lines[block[0]].lstrip(" ").startswith("-"):
            self._refuse(f"a {key} section that is not a block sequence")
        return self._insert_after(start, " " * self._indent(block[0]) + encoded)


class JsonDocument:
    def __init__(self, text):
        self.text = text or "{}\n"
        self.spans = {}
        self.ends = {}
        self.pos = 0
        self.value = self._value(())
        self._space()
        if self.pos != len(self.text) or not isinstance(self.value, dict):
            raise ConnectError("Expected a JSON/JSONC object configuration.")

    def _space(self):
        while self.pos < len(self.text):
            match = re.match(
                r"(?:\s+|//[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)", self.text[self.pos :]
            )
            if not match:
                return
            self.pos += len(match[0])

    def _value(self, path):
        self._space()
        start = self.pos
        if self.text[self.pos : self.pos + 1] == "{":
            self.pos += 1
            result = {}
            while True:
                self._space()
                if self.text[self.pos : self.pos + 1] == "}":
                    self.ends[path] = self.pos
                    self.pos += 1
                    break
                key, length = self._decode()
                if not isinstance(key, str) or key in result:
                    raise ConnectError(
                        "Configuration has a duplicate or invalid JSON key."
                    )
                self.pos += length
                self._space()
                if self.text[self.pos : self.pos + 1] != ":":
                    raise ConnectError("Invalid JSON object configuration.")
                self.pos += 1
                result[key] = self._value(path + (key,))
                self._space()
                char = self.text[self.pos : self.pos + 1]
                if char == ",":
                    self.pos += 1
                elif char != "}":
                    raise ConnectError("Invalid JSON object separator.")
        elif self.text[self.pos : self.pos + 1] == "[":
            self.pos += 1
            result = []
            while True:
                self._space()
                if self.text[self.pos : self.pos + 1] == "]":
                    self.ends[path] = self.pos
                    self.pos += 1
                    break
                result.append(self._value(path + (len(result),)))
                self._space()
                char = self.text[self.pos : self.pos + 1]
                if char == ",":
                    self.pos += 1
                elif char != "]":
                    raise ConnectError("Invalid JSON array separator.")
        else:
            result, length = self._decode()
            self.pos += length
        self.spans[path] = (start, self.pos)
        return result

    def _decode(self):
        try:
            return json.JSONDecoder(
                parse_constant=lambda _: (_ for _ in ()).throw(ValueError())
            ).raw_decode(self.text[self.pos :])
        except ValueError:
            raise ConnectError(
                "Invalid JSON/JSONC configuration; it was not overwritten."
            ) from None

    def set(self, path, value):
        path = tuple(path)
        encoded = json.dumps(value, ensure_ascii=True, allow_nan=False)
        if path in self.spans:
            start, end = self.spans[path]
            updated = self.text[:start] + encoded + self.text[end:]
        else:
            parent = path[:-1]
            if parent not in self.spans:
                nested = value
                suffix = list(path)
                while tuple(suffix[:-1]) not in self.spans:
                    nested = {suffix.pop(): nested}
                return self.set(suffix, nested)
            obj = self.at(parent)
            if not isinstance(obj, dict):
                raise ConnectError("A configuration section is not an object.")
            last = next(reversed(obj)) if obj else None
            updated = self._insert(
                parent, last, f"{json.dumps(path[-1])}: {encoded}"
            )
        return JsonDocument(updated)

    def at(self, path):
        value = self.value
        for key in path:
            value = value[key]
        return value

    def append(self, path, value):
        """Append to an array, retaining its other items' bytes and comments."""
        path = tuple(path)
        if path not in self.spans:
            return self.set(path, [value])
        items = self.at(path)
        if not isinstance(items, list):
            raise ConnectError("A configuration section is not an array.")
        encoded = json.dumps(value, ensure_ascii=True, allow_nan=False)
        return JsonDocument(
            self._insert(path, len(items) - 1 if items else None, encoded)
        )

    def _insert(self, parent, last, entry):
        end = self.ends[parent]
        prefix = self.text[:end]
        # Insert a separator at the last value, before trailing comments.
        if last is not None:
            value_end = self.spans[parent + (last,)][1]
            tail = self.text[value_end:end]
            significant = re.sub(r"\s+|//[^\n]*(?:\n|$)|/\*[\s\S]*?\*/", "", tail)
            if not significant.startswith(","):
                prefix = self.text[:value_end] + "," + self.text[value_end:end]
        indent = "  " * (len(parent) + 1)
        return prefix + f"\n{indent}{entry}\n" + "  " * len(parent) + self.text[end:]


def toml_provider(text, endpoint, key, model, client_login):
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        raise ConnectError(
            "Invalid Codex TOML; configuration was not overwritten."
        ) from None
    if not isinstance(data.get("model_providers", {}), dict):
        raise ConnectError("Codex model_providers is not a table.")
    if "ixway" in data.get("model_providers", {}):
        raise ConnectError(
            "Codex already has an unmanaged ixway provider. Rename it or disconnect the managed configuration first."
        )
    changes = {"model_provider": "ixway"}
    if model:
        changes["model"] = model
    # Only simple root scalar assignments are rewritten. All other TOML is
    # retained verbatim and the final parsed structure must match the intention.
    lines = text.splitlines(keepends=True)
    for field, value in changes.items():
        if field not in data:
            lines.insert(0, f"{field} = {json.dumps(value)}\n")
            continue
        found = False
        for i, line in enumerate(lines):
            if line.lstrip().startswith("["):
                break
            if re.match(rf"^\s*{field}\s*=", line):
                try:
                    parsed = tomllib.loads(line)
                except tomllib.TOMLDecodeError:
                    break
                if field in parsed and isinstance(parsed[field], str):
                    lines[i] = f"{field} = {json.dumps(value)}\n"
                    found = True
                    break
        if not found:
            raise ConnectError(
                f"Codex {field} uses an unsupported TOML layout; simplify that root assignment before connecting."
            )
    provider = {
        "name": "Ixway",
        "base_url": endpoint + "/v1",
        "wire_api": "responses",
        "requires_openai_auth": client_login,
        "supports_websockets": False,
        "http_headers": {"x-ixway-key": key, "x-ixway-harness": "codex"},
    }
    block = "\n[model_providers.ixway]\n"
    for field, value in provider.items():
        if isinstance(value, dict):
            encoded = (
                "{ "
                + ", ".join(
                    f"{json.dumps(k)} = {json.dumps(v)}" for k, v in value.items()
                )
                + " }"
            )
        else:
            encoded = json.dumps(value)
        block += f"{field} = {encoded}\n"
    result = "".join(lines) + block
    expected = {
        **data,
        **changes,
        "model_providers": {**data.get("model_providers", {}), "ixway": provider},
    }
    try:
        if tomllib.loads(result) != expected:
            raise ValueError()
    except ValueError:
        raise ConnectError("Cannot safely merge this Codex TOML layout.") from None
    return result
