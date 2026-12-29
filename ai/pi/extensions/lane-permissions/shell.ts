// Parses and splits shell commands without running them. Anything unclear returns undefined.

export const SIMPLE_TOKEN = /^[A-Za-z0-9_./:+,=@~^-]+$/;

export const OPAQUE_SHELL_TOKEN = "\0opaque-shell";

export const OPAQUE_HEREDOC_TOKEN = "\0opaque-heredoc";

export const OUTPUT_REDIRECT_TOKEN = "\0output-redirect";

export const ENV_PROGRAMS = new Set(["env", "/usr/bin/env", "/bin/env"]);

export function shellWords(command) {
  const words = [];
  let index = 0;
  while (index < command.length) {
    while (command[index] === " " || command[index] === "\t") index += 1;
    if (index >= command.length) break;
    let word = "",
      started = false;
    while (index < command.length && command[index] !== " " && command[index] !== "\t") {
      const char = command[index];
      if (char === "\n" || char === "\r" || ";&|<>`()".includes(char)) return undefined;
      if (char === "'") {
        started = true;
        const end = command.indexOf("'", index + 1);
        if (end < 0) return undefined;
        word += command.slice(index + 1, end);
        index = end + 1;
        continue;
      }
      if (char === '"') {
        started = true;
        index += 1;
        while (index < command.length && command[index] !== '"') {
          const next = command[index];
          if (next === "$" || next === "`" || next === "\n" || next === "\r") return undefined;
          if (next === "\\") {
            const escaped = command[index + 1];
            if (escaped === "\\" || escaped === '"' || escaped === "$" || escaped === "`") {
              if (escaped === "$" || escaped === "`") return undefined;
              word += escaped;
              index += 2;
              continue;
            }
            return undefined;
          }
          word += next;
          index += 1;
        }
        if (command[index] !== '"') return undefined;
        index += 1;
        continue;
      }
      if (char === "\\" || char === "$" || char === "#" || "*?[]{}~!".includes(char))
        return undefined;
      word += char;
      started = true;
      index += 1;
    }
    if (!started) return undefined;
    words.push(word);
  }
  return words.length > 0 ? words : undefined;
}

export function simpleWords(command, allowHome = false) {
  const trimmed = command.trim();
  if (
    !trimmed ||
    /[\r\n\v\f\u0085\u00a0\u1680\u180e\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff;&|<>`$\\'"(){}\[\]*?!]/.test(
      trimmed,
    )
  )
    return undefined;
  const words = trimmed.split(/[ \t]+/);
  if (!allowHome && words.some((word) => word.startsWith("~"))) return undefined;
  return words.every((word) => SIMPLE_TOKEN.test(word)) ? words : undefined;
}

function ansiShellEscape(source, start) {
  const ch = source[start];
  if (ch === "\n") return { text: "", next: start + 1 };
  if (ch === "c") {
    const control = source[start + 1];
    if (control === undefined || control === "'") return { text: "\\c", next: start + 1 };
    const code = control === "?" ? 127 : control.toUpperCase().charCodeAt(0) & 31;
    return { text: String.fromCharCode(code), next: control === "\\" ? start + 1 : start + 2 };
  }
  if (ch === "u" || ch === "U") {
    const width = ch === "u" ? 4 : 8;
    const hex = source.slice(start + 1).match(new RegExp(`^[0-9A-Fa-f]{1,${width}}`))?.[0];
    if (hex) {
      const point = Number.parseInt(hex, 16);
      if (point <= 1114111 && !(point >= 55296 && point <= 57343))
        return {
          text: String.fromCodePoint(point),
          next: start + 1 + hex.length,
        };
    }
    return { text: "", next: start + 1 };
  }
  if (ch === "x") {
    const hex = source.slice(start + 1).match(/^[0-9A-Fa-f]{1,2}/)?.[0];
    return hex
      ? {
          text: String.fromCharCode(Number.parseInt(hex, 16)),
          next: start + 1 + hex.length,
        }
      : { text: "x", next: start + 1 };
  }
  const octal = source.slice(start).match(/^[0-7]{1,3}/)?.[0];
  if (octal)
    return {
      text: String.fromCharCode(Number.parseInt(octal, 8)),
      next: start + octal.length,
    };
  const escapes = {
    a: "",
    b: "\b",
    e: "",
    E: "",
    f: "\f",
    n: "\n",
    r: "\r",
    t: "\t",
    v: "\v",
    "\\": "\\",
    "'": "'",
    '"': '"',
  };
  return { text: escapes[ch ?? ""] ?? ch ?? "", next: start + 1 };
}

function commandSubstitutionEnd(command, start) {
  let depth = 1;
  let quote;
  let commandStart = true;
  const caseDepths = [];
  for (let i = start; i < command.length; i += 1) {
    const ch = command[i];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      continue;
    }
    const word = /[A-Za-z_]/.test(ch)
      ? command.slice(i).match(/^[A-Za-z_][A-Za-z0-9_]*/)?.[0]
      : undefined;
    if (word) {
      if (commandStart && word === "case") caseDepths.push(depth);
      if (commandStart && word === "esac" && caseDepths.at(-1) === depth) caseDepths.pop();
      commandStart = false;
      i += word.length - 1;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch === "'" ? "single" : "double";
      commandStart = false;
      continue;
    }
    if (ch === "\\") {
      i += 1;
      commandStart = false;
      continue;
    }
    if (ch === "$" && command[i + 1] === "(") {
      depth += 1;
      i += 1;
      commandStart = false;
      continue;
    }
    if (ch === "(") {
      depth += 1;
      commandStart = true;
      continue;
    }
    if (ch === ")") {
      if (caseDepths.at(-1) === depth) {
        commandStart = true;
        continue;
      }
      if (--depth === 0) return i;
      commandStart = true;
      continue;
    }
    if (";&|\n".includes(ch)) commandStart = true;
    else if (!/\s/.test(ch)) commandStart = false;
  }
  return undefined;
}

function backtickEnd(command, start) {
  for (let i = start; i < command.length; i += 1) {
    if (command[i] === "`") return i;
    if (command[i] === "\\") i += 1;
  }
  return undefined;
}

function unquotedHeredocOffset(line) {
  let single = false;
  let double = false;
  let wordStarted = false;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (ch === "\\" && !single) {
      wordStarted = true;
      i += 1;
      continue;
    }
    if (ch === "'" && !double) {
      single = !single;
      continue;
    }
    if (ch === '"' && !single) {
      double = !double;
      continue;
    }
    if (!single && !double && ch === "#" && !wordStarted) return undefined;
    if (!single && !double && ";&|()".includes(ch)) wordStarted = false;
    if (!single && !double && ch === "<" && line[i + 1] === "<") return i;
    wordStarted = !" \t;&|()".includes(ch);
  }
  return undefined;
}

function withoutHeredocBodies(command) {
  const lines = command.match(/.*(?:\r\n|\n|\r|$)/g)?.filter((line) => line.length > 0) ?? [];
  const output = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const heredocs = [];
    let cursor = 0;
    while (cursor < line.length) {
      const relativeOffset = unquotedHeredocOffset(line.slice(cursor));
      if (relativeOffset === undefined) break;
      const offset = cursor + relativeOffset;
      const match = line
        .slice(offset)
        .match(/^<<(-?)\s*((?:\\.|'[^']*'|"[^"]*"|[^\s;&|<>()'"]+)+)/);
      if (!match) break;
      const parsedDelimiter = shellTokens(`parse ${match[2]}`)[0]?.[1];
      if (parsedDelimiter === undefined) break;
      heredocs.push({
        stripTabs: match[1] === "-",
        delimiter: parsedDelimiter,
        expands: !/[\\'"]/.test(match[2]),
      });
      cursor = offset + match[0].length;
    }
    for (const heredoc of heredocs) {
      const body = [];
      while (++i < lines.length) {
        const bodyLine = lines[i];
        const candidate = bodyLine.replace(/\r?\n$|\r$/, "");
        if ((heredoc.stripTabs ? candidate.replace(/^\t+/, "") : candidate) === heredoc.delimiter)
          break;
        body.push(bodyLine);
      }
      if (!heredoc.expands) continue;
      const source = body.join("");
      for (let j = 0; j < source.length; j += 1) {
        if (source[j] === "$" && source[j + 1] === "(") {
          const end = commandSubstitutionEnd(source, j + 2);
          if (end === undefined) output.push(`${OPAQUE_HEREDOC_TOKEN}\n`);
          else {
            output.push(`${source.slice(j + 2, end)}\n`);
            j = end;
          }
        } else if (source[j] === "`") {
          const end = backtickEnd(source, j + 1);
          if (end !== undefined) {
            output.push(`${source.slice(j + 1, end)}\n`);
            j = end;
          }
        }
      }
    }
    output.push(line);
  }
  return output.join("");
}

export function shellTokens(command) {
  command = withoutHeredocBodies(command);
  const segments = [];
  let tokens = [];
  let word = "";
  let started = false;
  let quote;
  let ansiTruncated = false;
  const flushWord = () => {
    if (!started) return;
    tokens.push(word);
    word = "";
    started = false;
  };
  const flushSegment = () => {
    flushWord();
    if (tokens.length > 0) segments.push(tokens);
    tokens = [];
  };
  const appendNested = (start, end) => {
    segments.push(...shellTokens(command.slice(start, end)));
    started = true;
  };
  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      else {
        started = true;
        word += ch;
      }
      continue;
    }
    if (quote === "ansi-single") {
      if (ch === "'") {
        quote = undefined;
        ansiTruncated = false;
      } else if (!ansiTruncated && ch === "\\") {
        const decoded = ansiShellEscape(command, i + 1);
        started = true;
        ansiTruncated = decoded.text.includes("\0");
        if (!ansiTruncated) word += decoded.text;
        i = decoded.next - 1;
      } else if (ch === "\\") {
        i += 1;
      } else if (!ansiTruncated) {
        started = true;
        word += ch;
      }
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      else if (ch === "$" && next === "(") {
        const end = commandSubstitutionEnd(command, i + 2);
        if (end === undefined) segments.push([OPAQUE_SHELL_TOKEN]);
        else {
          appendNested(i + 2, end);
          i = end;
        }
      } else if (ch === "`") {
        const end = backtickEnd(command, i + 1);
        if (end !== undefined) {
          appendNested(i + 1, end);
          i = end;
        }
      } else if (
        ch === "\\" &&
        (next === "\n" || next === '"' || next === "\\" || next === "$" || next === "`")
      ) {
        if (next === "\n") i += 1;
        else {
          started = true;
          word += next;
          i += 1;
        }
      } else {
        started = true;
        word += ch;
      }
      continue;
    }
    if (ch === "'" || (ch === "$" && next === "'")) {
      started = true;
      quote = ch === "$" ? "ansi-single" : "single";
      if (ch === "$") i += 1;
      continue;
    }
    if (ch === '"' || (ch === "$" && next === '"')) {
      started = true;
      quote = "double";
      if (ch === "$") i += 1;
      continue;
    }
    if (ch === "`") {
      const end = backtickEnd(command, i + 1);
      if (end !== undefined) {
        appendNested(i + 1, end);
        i = end;
      }
      continue;
    }
    if (ch === "\\") {
      if (next === "\n" || next === "\r") {
        i += 1;
        if (next === "\r" && command[i + 1] === "\n") i += 1;
      } else if (next !== undefined) {
        started = true;
        word += next;
        i += 1;
      }
      continue;
    }
    if (ch === "#" && !started) {
      while (i < command.length && command[i] !== "\n" && command[i] !== "\r") i += 1;
      flushSegment();
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
      flushWord();
      if (ch === "\n" || ch === "\r") flushSegment();
      continue;
    }
    if (ch === "<" || ch === ">" || (ch === "&" && next === ">")) {
      const outputRedirect = ch === ">" || next === ">";
      if (/^\d+$/.test(word)) {
        word = "";
        started = false;
      } else flushWord();
      i += 1;
      while (i < command.length && "<>&|".includes(command[i])) i += 1;
      while (i < command.length && (command[i] === " " || command[i] === "\t")) i += 1;
      const start = i;
      let redirectQuote;
      if (
        (command[start] === "$" && command[start + 1] === "(") ||
        ((command[start] === "<" || command[start] === ">") && command[start + 1] === "(")
      ) {
        const end = commandSubstitutionEnd(command, start + 2);
        if (end !== undefined) {
          segments.push(...shellTokens(command.slice(start + 2, end)));
          i = end;
          continue;
        }
      }
      while (i < command.length) {
        const rc = command[i];
        if (redirectQuote === "single") {
          if (rc === "'") redirectQuote = undefined;
        } else if (redirectQuote === "double") {
          if (rc === '"') redirectQuote = undefined;
        } else if (rc === "'" || rc === '"') redirectQuote = rc === "'" ? "single" : "double";
        else if (rc === "\\") i += 1;
        else if (/\s/.test(rc) || ";|&()<>".includes(rc)) break;
        i += 1;
      }
      const operand = command.slice(start, i);
      if (outputRedirect && !(next === "&" && /^(?:\d+|-)$/.test(operand)))
        tokens.push(OUTPUT_REDIRECT_TOKEN);
      if (operand && hasUnquotedShellExpansion(operand, true))
        segments.push(...shellTokens(operand));
      i -= 1;
      continue;
    }
    if (";&|()".includes(ch)) {
      flushSegment();
      continue;
    }
    started = true;
    word += ch;
  }
  flushSegment();
  return segments;
}

export function hasUnquotedShellExpansion(
  command,
  substitutionOnly = false,
  variableExpansion = false,
) {
  let quote;
  const unsafeParameterExpansion = (start) => {
    const end = command.indexOf("}", start + 2);
    if (end < 0) return true;
    const expression = command.slice(start + 2, end);
    return !/^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
      expression,
    );
  };
  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "ansi-single") {
      if (ch === "\\") i += 1;
      else if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      else if (
        ch === "`" ||
        (ch === "$" &&
          (!substitutionOnly ||
            next === "(" ||
            next === "[" ||
            (next === "{" && (variableExpansion || unsafeParameterExpansion(i))) ||
            (variableExpansion && /^[A-Za-z0-9_@#?$!-]$/.test(next))))
      )
        return true;
      else if (
        ch === "\\" &&
        (next === '"' || next === "\\" || next === "$" || next === "`" || next === "\n")
      )
        i += 1;
      continue;
    }
    if (ch === "'") quote = "single";
    else if (ch === '"') quote = "double";
    else if (ch === "$" && next === "'") {
      quote = "ansi-single";
      i += 1;
    } else if (ch === "\\") i += 1;
    else if (
      ch === "`" ||
      (ch === "$" &&
        (!substitutionOnly ||
          next === "(" ||
          next === "[" ||
          (next === "{" && (variableExpansion || unsafeParameterExpansion(i))) ||
          (variableExpansion && /^[A-Za-z0-9_@#?$!-]$/.test(next)))) ||
      (!substitutionOnly && "*?[]{}~".includes(ch))
    )
      return true;
  }
  return quote !== undefined;
}

export function shellAssignment(token) {
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(token);
}

export function commandMatches(token, names) {
  return names.some(
    (name) => token === name || token === `/usr/bin/${name}` || token === `/bin/${name}`,
  );
}

export function stripLiteralEnvironment(words) {
  const remaining = [...words];
  const assignment = /^([A-Za-z_][A-Za-z0-9_]*)=[A-Za-z0-9_./:+,@~^-]*$/;
  const safeName = (name) =>
    name === "CI" ||
    name.startsWith("CI_") ||
    name === "TERM" ||
    name === "NO_COLOR" ||
    name === "FORCE_COLOR" ||
    name === "TZ" ||
    name === "LANG" ||
    name.startsWith("LC_") ||
    name === "PAGER";
  const consumeAssignments = () => {
    let count = 0;
    while (remaining.length > 0) {
      const match = remaining[0]?.match(assignment);
      if (!match || !safeName(match[1])) break;
      remaining.shift();
      count += 1;
    }
    return count;
  };
  if (remaining[0] && ENV_PROGRAMS.has(remaining[0])) {
    remaining.shift();
    if (consumeAssignments() === 0) return undefined;
  } else consumeAssignments();
  return remaining.length > 0 && !assignment.test(remaining[0]) ? remaining : undefined;
}

export function unwrapRoutineWrapper(words) {
  let remaining = [...words],
    wrapped = false;
  for (let count = 0; count < 8; count += 1) {
    const program = remaining[0];
    if (program && ENV_PROGRAMS.has(program)) {
      wrapped = true;
      remaining.shift();
      let option = false;
      while (remaining[0]) {
        const assignment = remaining[0].match(/^([A-Za-z_][A-Za-z0-9_]*)=/);
        if (assignment) {
          if (/^(?:PATH|GIT_|GH_|LD_|DYLD_|NODE_OPTIONS$|PYTHONPATH$)/.test(assignment[1]))
            return undefined;
          remaining.shift();
          option = true;
          continue;
        }
        if (remaining[0] === "-u" || remaining[0] === "--unset") {
          if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(remaining[1] ?? "")) return undefined;
          remaining.splice(0, 2);
          option = true;
          continue;
        }
        if (remaining[0] === "--") {
          remaining.shift();
          break;
        }
        if (remaining[0].startsWith("-")) return undefined;
        break;
      }
      if (!remaining[0] || !option) continue;
      continue;
    }
    if (program === "command" || program === "builtin") {
      wrapped = true;
      if (remaining[1]?.startsWith("-"))
        return remaining[1] === "--" ? remaining.slice(2) : undefined;
      remaining.shift();
      continue;
    }
    break;
  }
  return wrapped && remaining.length > 0 ? remaining : undefined;
}

export function conservativeCaseBlock(command) {
  const block = command.match(
    /^case\s+"?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"?\s+in\s+([\s\S]*?)\s+esac$/,
  );
  if (!block) return false;
  let arms = block[2].trim();
  let count = 0;
  while (arms) {
    const arm = arms.match(/^([^)]*)\)\s*(exit\s+[01])\s*;;(?:\s*|$)([\s\S]*)$/);
    if (!arm || /[$`();|&<>'"\\\r\n]/.test(arm[1]) || !arm[1].trim()) return false;
    count += 1;
    arms = arm[3].trim();
  }
  return count > 0;
}

function splitCaseShellChain(command) {
  const found = command.match(/(^|;)\s*case\s+"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"?\s+in\b/);
  if (!found || found.index === undefined) return undefined;
  const keyword = command.indexOf("case", found.index);
  const end = command.indexOf("esac", keyword + 4);
  if (end < 0) return [];
  if (/[A-Za-z0-9_]/.test(command[end + 4] ?? "")) return [];
  const blockEnd = end + 4;
  const prefix = command.slice(0, keyword).replace(/;\s*$/, "").trim();
  const suffix = command
    .slice(blockEnd)
    .replace(/^\s*;\s*/, "")
    .trim();
  const block = command.slice(keyword, blockEnd).trim();
  if (!conservativeCaseBlock(block)) return [];
  const onePart = (part) => (part ? (splitShellChain(part) ?? [part]) : []);
  return [...onePart(prefix), block, ...onePart(suffix)];
}

export function splitShellChain(command, separators) {
  const caseChain = splitCaseShellChain(command);
  if (caseChain) return caseChain.length > 1 ? caseChain : undefined;
  const commands = [];
  let start = 0;
  let quote;
  let parameterDepth = 0;
  let substitutionDepth = 0;
  for (let i = 0; i < command.length; i += 1) {
    const char = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (char === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (char === '"') quote = undefined;
      else if (char === "\\" && ['"', "\\", "$", "`", "\n"].includes(next)) i += 1;
      continue;
    }
    if (char === "'" || char === '"') {
      quote = char === "'" ? "single" : "double";
      continue;
    }
    if (char === "\\") {
      i += 1;
      continue;
    }
    if (char === "$" && next === "(") {
      substitutionDepth += 1;
      i += 1;
      continue;
    }
    if (substitutionDepth > 0) {
      if (char === "(") substitutionDepth += 1;
      else if (char === ")") substitutionDepth -= 1;
      continue;
    }
    if (char === "$" && next === "{") {
      parameterDepth += 1;
      i += 1;
      continue;
    }
    if (parameterDepth > 0) {
      if (char === "{") parameterDepth += 1;
      else if (char === "}" && --parameterDepth < 0) return undefined;
      continue;
    }
    if (
      char === "(" ||
      char === ")" ||
      char === "\n" ||
      char === "\r" ||
      (char === "&" && next !== "&" && command[i - 1] !== ">" && next !== ">")
    )
      return undefined;
    if (char === ";" || char === "|" || (char === "&" && next === "&")) {
      const unit = command.slice(start, i).trim();
      if (!unit) return undefined;
      commands.push(unit);
      const doubled = char === "&" || (char === "|" && next === "|");
      separators?.push(doubled ? char + next : char);
      if (doubled) i += 1;
      start = i + 1;
    }
  }
  if (quote !== undefined || parameterDepth !== 0 || substitutionDepth !== 0) return undefined;
  const unit = command.slice(start).trim();
  if (unit) commands.push(unit);
  return commands.length > 1 ? commands : undefined;
}

export function shellExpansionNames(command) {
  const names = new Set();
  let quote;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "\\") {
      index += 1;
      continue;
    }
    if ((char === "'" && quote !== "double") || (char === '"' && quote !== "single")) {
      quote =
        quote === (char === "'" ? "single" : "double")
          ? undefined
          : char === "'"
            ? "single"
            : "double";
      continue;
    }
    if (char !== "$" || quote === "single") continue;
    let name;
    if (command[index + 1] === "{") {
      const close = command.indexOf("}", index + 2);
      name =
        close < 0
          ? undefined
          : command.slice(index + 2, close).match(/^([A-Za-z_][A-Za-z0-9_]*)/)?.[1];
      if (close >= 0) index = close;
    } else name = command.slice(index + 1).match(/^([A-Za-z_][A-Za-z0-9_]*)/)?.[1];
    if (name) names.add(name);
  }
  return names;
}

function singleShellWords(command) {
  const segments = shellTokens(command);
  return segments.length === 1 ? segments[0] : undefined;
}

export function transparentTimeWords(words) {
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (base !== "time" || !["time", "/usr/bin/time", "/bin/time"].includes(words[0]))
    return undefined;
  let index = 1;
  while (["-v", "--verbose", "-p", "--portability"].includes(words[index] ?? "")) index += 1;
  return index > 1 && words.length > index
    ? words.slice(index)
    : index === 1 && words.length > 1
      ? words.slice(1)
      : undefined;
}

export function hasUnquotedSimpleVariableExpansion(command) {
  let quote;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "\\") {
      index += 1;
      continue;
    }
    if ((char === "'" && quote !== "double") || (char === '"' && quote !== "single")) {
      quote =
        quote === (char === "'" ? "single" : "double")
          ? undefined
          : char === "'"
            ? "single"
            : "double";
      continue;
    }
    if (
      !quote &&
      char === "$" &&
      (command[index + 1] === "{" || /^[A-Za-z_]/.test(command[index + 1] ?? ""))
    ) {
      if (command[index + 1] !== "{") return true;
      const close = command.indexOf("}", index + 2);
      const expression = close < 0 ? "" : command.slice(index + 2, close);
      if (
        close >= 0 &&
        /^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
          expression,
        )
      )
        return true;
    }
  }
  return false;
}

export function literalSafeParameterOperations(command) {
  return command.replace(
    /\$\{[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))\}/g,
    "__PI_LITERAL_VALUE__",
  );
}

export function literalSafeVariableExpansions(command) {
  let output = "";
  let single = false;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "'") {
      single = !single;
      output += char;
      continue;
    }
    if (!single && char === "$") {
      if (command[index + 1] === "{") {
        const close = command.indexOf("}", index + 2);
        const expression = close < 0 ? "" : command.slice(index + 2, close);
        if (
          close >= 0 &&
          /^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
            expression,
          )
        ) {
          output += "__PI_LITERAL_VALUE__";
          index = close;
          continue;
        }
      }
      const name = command.slice(index + 1).match(/^[A-Za-z_][A-Za-z0-9_]*/)?.[0];
      if (name) {
        output += "__PI_LITERAL_VALUE__";
        index += name.length;
        continue;
      }
    }
    output += char;
  }
  return output;
}

export function parseForms(command) {
  const literalized = literalSafeVariableExpansions(command);
  const simple = simpleWords(command);
  const simpleWithHome = simpleWords(command, true);
  const strictShell = shellWords(literalized);
  const shell = hasUnquotedShellExpansion(command) ? undefined : singleShellWords(literalized);
  const wrapperShell = strictShell;
  const allowWords =
    unwrapRoutineWrapper(wrapperShell ?? simple ?? []) ??
    (simple ? stripLiteralEnvironment(simple) : literalized !== command ? strictShell : shell);
  return {
    simple: simple,
    simpleWithHome: simpleWithHome,
    strictShell: strictShell,
    shell: shell,
    wrapperShell: wrapperShell,
    allowWords: allowWords,
    hasLiteralExpansion: literalized !== command,
    hasUnquotedLiteralExpansion: hasUnquotedSimpleVariableExpansion(command),
  };
}
