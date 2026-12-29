import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { Context, Effect } from 'effect'
import * as S from 'effect/Schema'
import { makeFormatterStandardSchemaV1 } from 'effect/SchemaIssue'

assert(process.argv.length === 3 && process.argv[2], 'Expected a path to the Zig comparison program')
const program = resolve(process.argv[2])
const schemas = JSON.parse(readFileSync(new URL('./schemas.json', import.meta.url), 'utf8'))

function compile(spec, optional) {
  if (typeof spec === 'string') {
    const primitives = {
      string: S.String, number: S.Number, boolean: S.Boolean, null: S.Null, unknown: S.Unknown,
      json: S.Json,
      nonempty: S.NonEmptyString,
      shortText: S.String.check(S.isMinLength(1), S.isMaxLength(1)),
      int: S.Int,
      ordinal: S.Int.check(S.isGreaterThanOrEqualTo(0)),
      percentage: S.Int.check(S.isGreaterThanOrEqualTo(0), S.isLessThanOrEqualTo(100))
    }
    assert(Object.hasOwn(primitives, spec), 'Unknown primitive ' + spec)
    return primitives[spec]
  }
  assert.equal(Object.keys(spec).length, 1)
  if ('literal' in spec) return S.Literal(spec.literal)
  if ('literals' in spec) return S.Literals(spec.literals)
  if ('taggedUnion' in spec) {
    return S.Union(spec.taggedUnion.map(member => {
      const [tag, ...rest] = member.struct
      assert.equal(tag.key, '_tag')
      const fields = Object.fromEntries(rest.map(({ key, schema }) => [key, compile(schema, optional)]))
      return S.TaggedStruct(tag.schema.literal, fields)
    }))
  }
  if ('nullable' in spec) return S.NullOr(compile(spec.nullable, optional))
  if ('array' in spec) return S.Array(compile(spec.array, optional))
  if ('record' in spec) return S.Record(S.String, compile(spec.record, optional))
  assert(spec.struct.length > 0)
  const fields = Object.fromEntries(spec.struct.map(({ key, schema, optional: isOptional, optionalKey }) => {
    const field = compile(schema, optional)
    return [key, isOptional ? optional(field) : optionalKey ? S.optionalKey(field) : field]
  }))
  assert.deepEqual(Object.keys(fields), spec.struct.map(field => field.key), 'Struct keys must be unique and in enumeration order')
  return S.Struct(fields)
}

const format = makeFormatterStandardSchemaV1()
function oracle(decode, source) {
  const result = decode(JSON.parse(source))
  if (result._tag === 'Success') return { ok: true, data: result.success }
  const [first] = format(result.failure.issue).issues
  assert(Array.isArray(first.path))
  return { ok: false, path: first.path }
}

// Supply each input at run time, reusing the same plan for a whole schema.
const Input = Context.Service('effect-schema-zig/parity/Input')
function throughService(schema) {
  const read = Effect.flatMap(Effect.service(Input), S.decodeUnknownEffect(schema))
  const attempt = Effect.result(read)
  return input => Effect.runSync(Effect.provideService(attempt, Input, input))
}

const cases = []
const seen = new Set()
function raw(name, source) {
  assert(Object.hasOwn(schemas, name), 'Missing schema ' + name)
  const id = name + '\0' + source
  if (seen.has(id)) return
  seen.add(id)
  cases.push({ name, source })
}
function add(name, ...inputs) {
  for (const value of inputs) raw(name, JSON.stringify(value))
}

const boundaries = [
  null, false, true, 0, 1, -1.25, Number.MIN_VALUE, Number.MIN_SAFE_INTEGER, Number.MAX_SAFE_INTEGER,
  '', '0', 'false', 'é', 'e\u0301', 'ready', 'READY', 'Ready', '🚪', ' \t\n"\\\0',
  [], [null], {}, { z: 1, a: [true, { b: 0, a: '' }] }
]
for (const name of Object.keys(schemas)) add(name, ...boundaries)
// agent/chain/src/CallKey.ts (Ordinal) and agent/harness/src/Cell.ts (Handle)
for (const name of ['int', 'Ordinal', 'percentage']) {
  for (const text of ['-0', '1e2', '1.0000000000000002', '-9007199254740992', '9007199254740992']) raw(name, text)
  for (let i = -3; i <= 103; i++) add(name, i, i + 0.5)
}
for (const text of [' ', '\t', '\0', '\uffff', '\u{10000}', '🚀', '👩‍💻', 'a🚀', 'e\u0301']) {
  add('shortText', text)
  add('nonempty', text)
  add('Handle', { checkpoint: text, extra: false })
}
add('Handle', { checkpoint: '' }, { checkpoint: null }, { checkpoint: 5 })
for (const n of [-1, 0, 1, 1.5, 100, 101, Number.MAX_SAFE_INTEGER, null, '0']) {
  add('progress', [{ position: 0 }, { position: n }], [{ position: 1, done: n }])
}
for (const name of ['number', 'zeroLiteral', 'nullableNumber', 'unknown']) {
  for (const source of ['-0', '0.0', '1e-38', '  7.5E+1\n', '3.141592653589793']) raw(name, source)
}
raw('string', '"\\uD83D\\uDEAA\\u0000\\t\\n\\/"')
raw('counts', '{"last":false,"10":null,"01":false,"2":"first"}')
raw('counts', '{"4294967295":false,"4294967294":false,"00":false}')
add('counts', { z: -1.25, '': 0, '🚪': 12 }, { '': 'bad', next: null })
add('matrix', [[false, null], [], [true]], [[false], [null, 1]], [[null, 'bad'], {}])
add('optionalOnly', { ignored: true }, { details: null }, { code: null }, { details: {} },
  { details: { ok: true, extra: 1 }, code: '' }, { details: { ok: null }, code: 1 })
add('envelope', { kind: 'event' }, { kind: 'unknown', body: null },
  ...boundaries.map(body => ({ ignored: 0, kind: 'event', extra: null, body })))
const item = { ok: true, label: 'leaf', tags: { z: '', a: '🦋' }, excess: 'strip' }
add('nested', { b: [null, item], a: [] }, { 'a.b': [null, { ...item, ok: 1 }] },
  { '0': [item, { ...item, tags: { '🚪': true } }], after: false })
raw('nested', '{"a":null,"3":[{},false],"1":[null,{"ok":false}]}')

for (const name of ['optionalTagged', 'keyTagged']) {
  add(name, {}, { inner: null }, { inner: {} })
  for (const label of ['a', 1]) {
    for (const tag of [{}, { ok: true }, { ok: false }, { state: 'ready' }, { state: 'other' },
      { ok: true, state: 'ready' }, { ok: true, state: false }, { ok: 1, state: 'ready' }]) {
      add(name, { inner: { label, ...tag } })
    }
  }
}
for (const kind of [null, false, 1, 1.25, '1.25']) {
  for (const note of [null, 0, 'tag']) {
    for (const value of [true, null]) add('numericTagged', { kind, note, value })
  }
}

// Starting from a valid example, remove one key or supply a different kind
// of value at each level. Keep the rest intact so every field is reachable.
function* variants(value) {
  if (value === null || typeof value !== 'object') return
  for (const key of Object.keys(value)) {
    if (!Array.isArray(value)) {
      const copy = { ...value }
      delete copy[key]
      yield copy
    }
    for (const alternate of [null, false, 1, '', [], {}, ...variants(value[key])]) {
      const copy = Array.isArray(value) ? [...value] : { ...value }
      copy[key] = alternate
      yield copy
    }
  }
}

function exercise(name, sample) {
  add(name, sample, ...variants(sample))
}

exercise('oddKeys', { 'ναί\0🚪': null, 'a/b~c.d': 4, '': true, 10: 'ten', 0: 0 })

// Synthetic inputs for public Smithers schemas at 0940dc5137c7a669981901f4f1510174acd85818,
// under packages/smithers. No application code is imported.
// build/build-cli/src/Resolver.ts
const site = { dynamic: false, specifier: './entry.ts' }
const glob = { globPatterns: ['*.ts', '!*.test.ts'], resolutionMode: 'import', mode: 'glob', ...site }
exercise('StoredRow', { specifiers: [glob], digest: 'fixture', ignored: 1 })
add('StoredRow', { digest: 'x', specifiers: [site, glob] },
  { digest: 'x', specifiers: [site, { ...glob, globPatterns: ['ok', null] }] },
  { specifiers: [null], digest: null })
for (const mode of ['require', 'reference', 'import-type', 'augmentation', 'triple-slash-path',
  'triple-slash-types', 'triple-slash-lib', 'glob', 'resolve', 'invalid']) {
  add('StoredRow', { digest: '', specifiers: [{ ...site, mode, resolutionMode: 'require' }] })
}

// flows/platform-browser/src/internal/RunReads.ts
const waiting = { wakeAtMs: 100, reason: 'fixture', kind: 'timer' }
const run = {
  origin: { actor: 'reader', door: 'browser' }, lastSeq: 9, waiting, cancelRequestedAtMs: null,
  parentRunId: 'parent', finishedAtMs: null, startedAtMs: 41, createdAtMs: 40,
  status: 'suspended', flowName: 'sample', runId: 'r'
}
exercise('RunList', { cursor: 'next', runs: [run] })
add('RunList', { runs: [], cursor: null }, { runs: [run, { ...run, origin: null, waiting: null }], cursor: '' },
  { runs: [run, { ...run, waiting: { ...waiting, kind: 'unknown' } }], cursor: false })
const value = { clipped: false, bytes: 4, text: 'data', extra: true }
const attempt = {
  error: null, outcome: value, finishedAtMs: 31, startedAtMs: 29, state: 'done', attempt: 2
}
const step = {
  attempts: [attempt], output: value, seq: 4, settledAtMs: 32, scheduledAtMs: 26,
  status: 'completed', kind: 'test', action: 'check', nodeId: 'n'
}
exercise('Step', step)
add('Step', { ...step, attempts: [], action: null, output: null },
  { ...step, attempts: [attempt, { ...attempt, outcome: { ...value, clipped: 1 } }] })

// flows/engine-store/src/internal/RetrySource.ts
exercise('NodeScheduled', { kind: 'sample', nodeId: 'n' })
exercise('NodeSettled', { childExecutionId: 'child', stepKeyDigests: ['a', 'b'], outcome: 'ok', nodeId: 'n' })
add('NodeSettled', { outcome: 'ok', nodeId: 'n' }, { outcome: 'ok', nodeId: 'n', stepKeyDigests: [] })
exercise('AttemptRecord', { attempt: 1, stepKeyDigest: 'a' })

// agent/chain/src/Outcome.ts. Script text and digest are ordinary JSON data.
for (const tag of [undefined, null, false, 0, '', 'Done', 'To', 'Park', 'Other']) {
  add('Outcome', { _tag: tag })
  for (const value of boundaries) {
    add('Outcome', { value, _tag: tag }, { _tag: tag, reason: value }, { script: value, _tag: tag })
  }
}
for (const code of ['approval', 'event', 'timer', 'quota', 'plugin', 'other', null]) {
  for (const message of ['', 'waiting', false]) add('Outcome', { reason: { message, code, extra: 1 }, _tag: 'Park' })
}
for (const text of [null, 'sample', 1]) {
  for (const digest of ['fixture', 0, undefined]) add('Outcome', { script: { digest, text }, _tag: 'To' })
}
const start = { _tag: 'start', name: 'test' }
for (const tag of [undefined, 'start', 'stop', 'other', null]) {
  for (const item of boundaries) {
    add('trail', { entries: [start, { _tag: tag, name: item, index: item }] })
  }
}

// Optional tagged structures can reject at the union boundary before
// decoding the fields. The key-only case checks the deeper diagnostics.
const expected = new Array(cases.length)
for (const [name, schema] of Object.entries(schemas)) {
  const compiled = compile(schema, S.optional)
  const decode = S.decodeUnknownResult(compiled)
  const lazy = throughService(compiled)
  const strict = S.decodeUnknownResult(compile(schema, S.optionalKey))
  const outcomes = new Set()
  for (const [i, row] of cases.entries()) {
    if (row.name !== name) continue
    const value = oracle(decode, row.source)
    assert.equal(JSON.stringify(oracle(lazy, row.source)), JSON.stringify(value), JSON.stringify(row))
    const asKey = oracle(strict, row.source)
    if (name === 'optionalTagged') assert.equal(value.ok, asKey.ok)
    else assert.equal(JSON.stringify(value), JSON.stringify(asKey), JSON.stringify(row))
    expected[i] = value
    outcomes.add(value.ok)
  }
  assert(outcomes.has(true) && (outcomes.has(false) || schema === 'unknown'), 'Insufficient cases for ' + name)
}

const dir = mkdtempSync(join(resolve(tmpdir()), 'effect-schema-'))
try {
  const file = join(dir, 'requests.json')
  writeFileSync(file, JSON.stringify({ schemas, cases }), { mode: 0o600 })
  for (const mode of [[], ['--via-service']]) {
    const output = execFileSync(program, [file, ...mode], { encoding: 'utf8', timeout: 60_000, maxBuffer: 16 << 20 })
    const lines = output.replace(/\r?\n$/, '').split(/\r?\n/)
    assert.equal(lines.length, cases.length, 'Response count')
    for (const [index, line] of lines.entries()) {
      // JSON.stringify serializes signed zero as 0. Compare at that boundary.
      const actual = JSON.parse(line, (_, value) => value === 0 ? 0 : value)
      const want = expected[index]
      const label = (mode[0] ?? 'direct') + ' #' + index + ' ' + JSON.stringify(cases[index])
      // Compare the JSON value, including key order within every decoded object.
      // The order of ok and data/path on the response envelope is immaterial.
      assert.deepEqual(actual, JSON.parse(JSON.stringify(want)), label)
      if (want.ok) assert.equal(JSON.stringify(actual.data), JSON.stringify(want.data), label + ' key order')
    }
  }
} finally {
  rmSync(dir, { recursive: true, force: true })
}

const passed = expected.filter(row => row.ok).length
console.log('Matched', cases.length, 'cases across', Object.keys(schemas).length,
  'schemas directly and through a service against Effect 4.1.1 (' + passed + ' accepted, ' + (cases.length - passed) + ' rejected)')
