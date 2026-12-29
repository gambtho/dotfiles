// Parses GraphQL documents passed to `gh api graphql`.

function graphqlTokens(source) {
  const tokens = [];
  for (let i = 0; i < source.length; ) {
    const ch = source[i];
    if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r" || ch === "," || ch === "\ufeff") {
      i += 1;
      continue;
    }
    if (ch === "#") {
      while (i < source.length && source[i] !== "\n" && source[i] !== "\r") i += 1;
      continue;
    }
    if (ch.charCodeAt(0) < 32 && ch !== "\t" && ch !== "\n" && ch !== "\r") return undefined;
    if (source.slice(i, i + 3) === '"""') {
      let end = i + 3;
      while (end < source.length) {
        if (source.slice(end, end + 4) === '\\"""') {
          end += 4;
          continue;
        }
        if (source.slice(end, end + 3) === '"""') break;
        end += 1;
      }
      if (source.slice(end, end + 3) !== '"""') return undefined;
      tokens.push({ kind: "value", text: source.slice(i + 3, end) });
      i = end + 3;
      continue;
    }
    if (ch === '"') {
      let text = "";
      i += 1;
      while (i < source.length) {
        const current = source[i++];
        if (current === '"') break;
        if (current === "\n" || current === "\r" || current.charCodeAt(0) < 32) return undefined;
        const code = current.charCodeAt(0);
        if (code >= 55296 && code <= 56319) {
          const low = source.charCodeAt(i);
          if (low < 56320 || low > 57343) return undefined;
          text += current + source[i++];
          continue;
        }
        if (code >= 56320 && code <= 57343) return undefined;
        if (current !== "\\") {
          text += current;
          continue;
        }
        const esc = source[i++];
        if (!esc) return undefined;
        if (esc === "u") {
          if (source[i] === "{") {
            const close = source.indexOf("}", i + 1);
            const hex = close < 0 ? "" : source.slice(i + 1, close);
            if (!/^[0-9A-Fa-f]{1,6}$/.test(hex)) return undefined;
            const unit = Number.parseInt(hex, 16);
            if (unit > 0x10ffff || (unit >= 0xd800 && unit <= 0xdfff)) return undefined;
            i = close + 1;
            text += String.fromCodePoint(unit);
            continue;
          }
          const hex = source.slice(i, i + 4);
          if (!/^[0-9A-Fa-f]{4}$/.test(hex)) return undefined;
          const unit = Number.parseInt(hex, 16);
          i += 4;
          if (unit >= 55296 && unit <= 56319) {
            const lowEsc = source.slice(i, i + 6).match(/^\\u([0-9A-Fa-f]{4})$/)?.[1];
            const low = lowEsc ? Number.parseInt(lowEsc, 16) : -1;
            if (low < 56320 || low > 57343) return undefined;
            i += 6;
            text += String.fromCharCode(unit, low);
            continue;
          }
          if (unit >= 56320 && unit <= 57343) return undefined;
          text += String.fromCodePoint(unit);
          continue;
        }
        if (!['"', "\\", "/", "b", "f", "n", "r", "t"].includes(esc)) return undefined;
        text += esc;
      }
      if (source[i - 1] !== '"') return undefined;
      tokens.push({ kind: "value", text: text });
      continue;
    }
    const name = source.slice(i).match(/^[_A-Za-z][_0-9A-Za-z]*/)?.[0];
    if (name) {
      tokens.push({
        kind: "name",
        text: name,
      });
      i += name.length;
      continue;
    }
    const number = source
      .slice(i)
      .match(/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/)?.[0];
    if (number) {
      i += number.length;
      if (/[_0-9A-Za-z.]/.test(source[i] ?? "")) return undefined;
      tokens.push({ kind: "value", text: number });
      continue;
    }
    if (source.slice(i, i + 3) === "...") {
      tokens.push({ kind: "punct", text: "..." });
      i += 3;
      continue;
    }
    if ("!$&():=@[]{|}".includes(ch)) {
      tokens.push({ kind: "punct", text: ch });
      i += 1;
      continue;
    }
    return undefined;
  }
  return tokens;
}

export function graphqlDocumentIsReadOnly(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens.length === 0) return false;
  let i = 0;
  let opCount = 0;
  let hasAnonymous = false;
  let nesting = 0;
  const nested = (parser) => {
    if (++nesting > 128) return false;
    try {
      return parser();
    } finally {
      nesting -= 1;
    }
  };
  const peek = (text) => tokens[i]?.kind !== "value" && tokens[i]?.text === text;
  const take = (text) => {
    const token = tokens[i];
    if (!token || (text !== undefined && (token.kind === "value" || token.text !== text)))
      return undefined;
    i += 1;
    return token;
  };
  const takeName = () => {
    const token = tokens[i];
    if (token?.kind !== "name") return undefined;
    i += 1;
    return token.text;
  };
  const typeReference = () => {
    if (take("["))
      return nested(() => {
        if (!typeReference() || !take("]")) return false;
        take("!");
        return true;
      });
    if (!takeName()) return false;
    take("!");
    return true;
  };
  const value = (constant) => {
    if (tokens[i]?.kind === "value") {
      i += 1;
      return true;
    }
    if (take("$")) return !constant && Boolean(takeName());
    if (take("["))
      return nested(() => {
        while (!take("]")) if (!value(constant)) return false;
        return true;
      });
    if (take("{"))
      return nested(() => {
        while (!take("}")) if (!takeName() || !take(":") || !value(constant)) return false;
        return true;
      });
    return Boolean(takeName());
  };
  const argumentsList = (constant) => {
    if (!take("(")) return true;
    let count = 0;
    while (!take(")")) {
      if (!takeName() || !take(":") || !value(constant)) return false;
      count += 1;
    }
    return count > 0;
  };
  const directives = (constant) => {
    while (take("@")) if (!takeName() || !argumentsList(constant)) return false;
    return true;
  };
  const variableDefinitions = () => {
    if (!take("(")) return true;
    let count = 0;
    while (!take(")")) {
      if (!take("$") || !takeName() || !take(":") || !typeReference()) return false;
      if (take("=") && !value(true)) return false;
      if (!directives(true)) return false;
      count += 1;
    }
    return count > 0;
  };
  const selection = () => {
    if (take("...")) {
      if (take("on")) return Boolean(takeName()) && directives(false) && selectionSet();
      if (peek("@")) return directives(false) && selectionSet();
      const spread = takeName();
      return Boolean(spread && spread !== "on" && directives(false));
    }
    if (!takeName()) return false;
    if (take(":")) if (!takeName()) return false;
    return argumentsList(false) && directives(false) && (!peek("{") || selectionSet());
  };
  const selectionSet = () => {
    if (!take("{")) return false;
    return nested(() => {
      let count = 0;
      while (!take("}")) {
        if (i >= tokens.length || !selection()) return false;
        count += 1;
      }
      return count > 0;
    });
  };
  while (i < tokens.length) {
    if (peek("{")) {
      if (opCount > 0 || hasAnonymous) return false;
      hasAnonymous = true;
      opCount += 1;
      if (!selectionSet()) return false;
      continue;
    }
    const head = takeName();
    if (!head) return false;
    if (head === "mutation" || head === "subscription") return false;
    if (head === "query") {
      if (hasAnonymous) return false;
      opCount += 1;
      if (tokens[i]?.kind === "name") i += 1;
      if (!variableDefinitions() || !directives(false) || !selectionSet()) return false;
      continue;
    }
    if (head === "fragment") {
      const name = takeName();
      if (
        !name ||
        name === "on" ||
        !take("on") ||
        !takeName() ||
        !directives(false) ||
        !selectionSet()
      )
        return false;
      continue;
    }
    return false;
  }
  return opCount > 0;
}

export function graphqlHasForbiddenField(source) {
  const tokens = graphqlTokens(source);
  if (!tokens) return /\b(?:mergePullRequest|enablePullRequestAutoMerge)\b/.test(source);
  return tokens.some(
    (token, i) =>
      token.kind === "name" &&
      (token.text === "mergePullRequest" || token.text === "enablePullRequestAutoMerge") &&
      tokens[i - 1]?.text !== "$" &&
      tokens[i - 1]?.text !== "..." &&
      tokens[i - 1]?.text !== "query" &&
      tokens[i - 1]?.text !== "mutation" &&
      tokens[i - 1]?.text !== "fragment" &&
      tokens[i + 1]?.text !== ":",
  );
}

export function reviewThreadMutationVariable(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens[0]?.text !== "mutation" || tokens[0]?.kind !== "name") return undefined;
  const variableStart = tokens[1]?.kind === "name" ? 2 : 1;
  const variableTokens = tokens.slice(variableStart);
  if (
    variableTokens[0]?.text !== "(" ||
    variableTokens[1]?.text !== "$" ||
    variableTokens[2]?.kind !== "name" ||
    variableTokens[3]?.text !== ":" ||
    variableTokens[4]?.text !== "ID" ||
    variableTokens[5]?.text !== "!" ||
    variableTokens[6]?.text !== ")"
  )
    return undefined;
  const rootOpen = variableStart + 7;
  if (tokens[rootOpen]?.text !== "{") return undefined;
  const variable = variableTokens[2].text;
  const rootNames = [];
  let depth = 1;
  let parentheses = 0;
  let close;
  for (let i = rootOpen + 1; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token.kind === "punct" && token.text === "{") depth += 1;
    else if (token.kind === "punct" && token.text === "}") {
      depth -= 1;
      if (depth === 0) {
        close = i;
        break;
      }
    } else if (token.kind === "punct" && token.text === "(") parentheses += 1;
    else if (token.kind === "punct" && token.text === ")") parentheses -= 1;
    else if (depth === 1 && parentheses === 0 && token.kind === "name") rootNames.push(token.text);
  }
  if (
    close !== tokens.length - 1 ||
    rootNames.length !== 1 ||
    !["resolveReviewThread", "unresolveReviewThread"].includes(rootNames[0])
  )
    return undefined;
  const call = [
    `name:${rootNames[0]}`,
    "punct:(",
    "name:input",
    "punct::",
    "punct:{",
    "name:threadId",
    "punct::",
    "punct:$",
    `name:${variable}`,
    "punct:}",
    "punct:)",
  ];
  for (let i = rootOpen + 1; i <= close - call.length; i += 1)
    if (
      call.every(
        (part, offset) => `${tokens[i + offset]?.kind}:${tokens[i + offset]?.text}` === part,
      )
    )
      return variable;
  return undefined;
}

function graphqlPunct(token, text) {
  return token?.kind === "punct" && token.text === text;
}

function graphqlCallVariables(source, fieldName, expected) {
  const tokens = graphqlTokens(source);
  if (!tokens) return { present: false, valid: false };
  let present = false;
  for (let i = 0; i < tokens.length; i += 1) {
    if (
      tokens[i]?.kind !== "name" ||
      tokens[i].text !== fieldName ||
      !graphqlPunct(tokens[i + 1], "(")
    )
      continue;
    present = true;
    const variables = new Map();
    let depth = 1;
    let index = i + 2;
    while (index < tokens.length && depth > 0) {
      const token = tokens[index];
      if (graphqlPunct(token, "(")) {
        depth += 1;
        index += 1;
        continue;
      }
      if (graphqlPunct(token, ")")) {
        depth -= 1;
        index += 1;
        continue;
      }
      if (depth === 1 && token?.kind === "name" && graphqlPunct(tokens[index + 1], ":")) {
        if (
          !graphqlPunct(tokens[index + 2], "$") ||
          tokens[index + 3]?.kind !== "name" ||
          variables.has(token.text)
        )
          return { present: present, valid: false };
        variables.set(token.text, tokens[index + 3].text);
        index += 4;
        continue;
      }
      return { present: present, valid: false };
    }
    if (
      depth !== 0 ||
      variables.size !== expected.size ||
      [...expected].some(([name, variable]) => variables.get(name) !== variable)
    )
      return { present: present, valid: false };
    i = index - 1;
  }
  return { present: present, valid: present };
}

export function graphqlOwnPullRequestScope(source) {
  const repository = graphqlCallVariables(
    source,
    "repository",
    new Map([
      ["owner", "owner"],
      ["name", "repo"],
    ]),
  );
  const pullRequest = graphqlCallVariables(source, "pullRequest", new Map([["number", "number"]]));
  return repository.present && repository.valid && pullRequest.present && pullRequest.valid;
}

export function graphqlOwnPullRequestOperation(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens[0]?.text !== "query") return false;
  let index = 1;
  if (tokens[index]?.kind === "name") index += 1;
  if (graphqlPunct(tokens[index], "(")) {
    let depth = 1;
    index += 1;
    while (index < tokens.length && depth > 0) {
      if (graphqlPunct(tokens[index], "(")) depth += 1;
      else if (graphqlPunct(tokens[index], ")")) depth -= 1;
      index += 1;
    }
    if (depth !== 0) return false;
  }
  if (
    !graphqlPunct(tokens[index], "{") ||
    tokens[index + 1]?.text !== "repository" ||
    !graphqlPunct(tokens[index + 2], "(")
  )
    return false;
  index += 3;
  let parentheses = 1;
  while (index < tokens.length && parentheses > 0) {
    if (graphqlPunct(tokens[index], "(")) parentheses += 1;
    else if (graphqlPunct(tokens[index], ")")) parentheses -= 1;
    index += 1;
  }
  if (
    parentheses !== 0 ||
    !graphqlPunct(tokens[index], "{") ||
    tokens[index + 1]?.text !== "pullRequest" ||
    !graphqlPunct(tokens[index + 2], "(")
  )
    return false;
  index += 3;
  parentheses = 1;
  while (index < tokens.length && parentheses > 0) {
    if (graphqlPunct(tokens[index], "(")) parentheses += 1;
    else if (graphqlPunct(tokens[index], ")")) parentheses -= 1;
    index += 1;
  }
  if (parentheses !== 0 || !graphqlPunct(tokens[index], "{")) return false;
  const directFields = new Set(["id", "number", "title", "url", "reviewThreads"]);
  const escapingSelections = new Set([
    "repository",
    "repositories",
    "baseRepository",
    "headRepository",
    "pullRequest",
    "pullRequests",
    "issue",
    "issues",
    "search",
    "source",
    "timeline",
    "timelineItems",
    "associatedPullRequests",
    "closingIssuesReferences",
  ]);
  let braces = 1;
  let selectionParentheses = 0;
  index += 1;
  while (index < tokens.length && braces > 0) {
    const token = tokens[index];
    if (graphqlPunct(token, "(")) selectionParentheses += 1;
    else if (graphqlPunct(token, ")")) selectionParentheses -= 1;
    if (token?.kind === "name" && selectionParentheses === 0) {
      if (
        (braces === 1 && !directFields.has(token.text)) ||
        (braces > 1 && escapingSelections.has(token.text))
      )
        return false;
    }
    if (graphqlPunct(token, "{")) braces += 1;
    else if (graphqlPunct(token, "}")) braces -= 1;
    index += 1;
  }
  if (braces !== 0 || !graphqlPunct(tokens[index], "}")) return false;
  index += 1;
  return graphqlPunct(tokens[index], "}") && index === tokens.length - 1;
}
