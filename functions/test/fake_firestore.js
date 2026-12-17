// In-memory Firestore + firebase-functions fakes for concurrency testing of the
// real callable handlers (no emulator, no network).
//
// Transaction model (optimistic, serializable):
//   * every tx.get/getAll/query records the version of what it read;
//   * writes are buffered; any read after a write throws (as Firestore does);
//   * at commit the read set is re-validated (documents by version, queries by
//     re-running them and comparing [path, version] lists). If anything changed
//     the attempt is discarded and the function re-runs, up to maxAttempts (5,
//     like the Admin SDK); then the call fails with code 10 / ABORTED;
//   * if the user function throws, the read set is validated too: an error raised
//     on a stale (inconsistent) view is retried, an error on a valid view is
//     propagated (Firestore never shows a transaction an inconsistent snapshot);
//   * validation + apply happen synchronously, so commits are atomic.
// Random `setImmediate` hops (driven by a seeded PRNG) are injected before and
// after every read and before every commit so that real interleavings happen and
// runs are reproducible by seed.
'use strict';

const DELETE = Symbol('FieldValue.delete');
const SERVER_TS = Symbol('FieldValue.serverTimestamp');

class Sentinel {
  constructor(kind, operand) { this.kind = kind; this.operand = operand; }
}

class Timestamp {
  constructor(seconds, nanoseconds) { this.seconds = seconds; this.nanoseconds = nanoseconds; }
  static fromMillis(ms) { return new Timestamp(Math.floor(ms / 1000), (ms % 1000) * 1e6); }
  static fromDate(d) { return Timestamp.fromMillis(d.getTime()); }
  static now() { return Timestamp.fromMillis(Date.now()); }
  toMillis() { return this.seconds * 1000 + Math.floor(this.nanoseconds / 1e6); }
  toDate() { return new Date(this.toMillis()); }
  isEqual(o) { return o instanceof Timestamp && o.seconds === this.seconds && o.nanoseconds === this.nanoseconds; }
}

const FieldValue = {
  delete: () => new Sentinel(DELETE),
  serverTimestamp: () => new Sentinel(SERVER_TS),
  increment: n => new Sentinel('increment', n),
  arrayUnion: (...items) => new Sentinel('arrayUnion', items),
  arrayRemove: (...items) => new Sentinel('arrayRemove', items),
};

class FirestoreError extends Error {
  constructor(code, status, message) { super(`${code} ${status}: ${message}`); this.code = code; this.status = status; this.fake = true; }
}

function clone(v) {
  if (v === null || typeof v !== 'object') return v;
  if (v instanceof Timestamp) return new Timestamp(v.seconds, v.nanoseconds);
  if (Array.isArray(v)) return v.map(clone);
  const out = {};
  for (const k of Object.keys(v)) out[k] = clone(v[k]);
  return out;
}

function isPlain(v) {
  const proto = Object.getPrototypeOf(v);
  return proto === Object.prototype || proto === null;
}

// Validates a value the way the Admin SDK does (ignoreUndefinedProperties=false)
// and returns a deep copy. Sentinels are kept (resolved at apply time).
function encode(v, path, ctx) {
  if (v === undefined) {
    throw new Error(`Value for argument "data" is not a valid Firestore document. Cannot use "undefined" as a Firestore value (found in field "${path}").`);
  }
  if (v === null || typeof v === 'boolean' || typeof v === 'string') return v;
  if (typeof v === 'number') return v;
  if (typeof v === 'bigint' || typeof v === 'function' || typeof v === 'symbol') {
    throw new Error(`Cannot use ${typeof v} as a Firestore value (found in field "${path}").`);
  }
  if (v instanceof Sentinel) {
    if (ctx.inArray) throw new Error(`FieldValue cannot be used inside arrays (field "${path}").`);
    if (v.kind === DELETE && !ctx.allowDelete) {
      throw new Error(`FieldValue.delete() must appear at the top-level and can only be used in update() or set() with {merge:true} (found in field "${path}").`);
    }
    return v;
  }
  if (v instanceof Timestamp) return new Timestamp(v.seconds, v.nanoseconds);
  if (v instanceof Date) return Timestamp.fromDate(v);
  if (Array.isArray(v)) {
    return v.map((item, i) => {
      if (Array.isArray(item)) throw new Error(`Cannot use nested arrays as Firestore values (found in field "${path}.${i}").`);
      return encode(item, `${path}.${i}`, { ...ctx, inArray: true, allowDelete: false });
    });
  }
  if (typeof v === 'object') {
    if (!isPlain(v)) throw new Error(`Couldn't serialize object of type "${v.constructor?.name}" (found in field "${path}").`);
    const out = {};
    for (const k of Object.keys(v)) out[k] = encode(v[k], path ? `${path}.${k}` : k, ctx);
    return out;
  }
  throw new Error(`Unsupported value in field "${path}"`);
}

function resolveSentinel(current, s, now) {
  switch (s.kind) {
    case SERVER_TS: return Timestamp.fromMillis(now);
    case 'increment': return (typeof current === 'number' ? current : 0) + s.operand;
    case 'arrayUnion': {
      const arr = Array.isArray(current) ? [...current] : [];
      for (const it of s.operand) if (!arr.some(x => JSON.stringify(x) === JSON.stringify(it))) arr.push(clone(it));
      return arr;
    }
    case 'arrayRemove': {
      const arr = Array.isArray(current) ? current : [];
      return arr.filter(x => !s.operand.some(it => JSON.stringify(x) === JSON.stringify(it)));
    }
    default: throw new Error('bad sentinel');
  }
}

// Apply encoded `data` into `target` (object), resolving sentinels. merge=true deep-merges maps.
function applyFields(target, data, merge, now) {
  for (const k of Object.keys(data)) {
    const v = data[k];
    if (v instanceof Sentinel) {
      if (v.kind === DELETE) delete target[k];
      else target[k] = resolveSentinel(target[k], v, now);
    } else if (merge && v && typeof v === 'object' && !Array.isArray(v) && !(v instanceof Timestamp) &&
      target[k] && typeof target[k] === 'object' && !Array.isArray(target[k])) {
      applyFields(target[k], v, true, now);
    } else if (v && typeof v === 'object' && !(v instanceof Timestamp)) {
      target[k] = stripSentinels(v, now);
    } else {
      target[k] = v;
    }
  }
  return target;
}

function stripSentinels(v, now) {
  if (v === null || typeof v !== 'object' || v instanceof Timestamp) return v;
  if (Array.isArray(v)) return v.map(x => stripSentinels(x, now));
  const out = {};
  for (const k of Object.keys(v)) {
    const x = v[k];
    if (x instanceof Sentinel) { if (x.kind !== DELETE) out[k] = resolveSentinel(undefined, x, now); } else out[k] = stripSentinels(x, now);
  }
  return out;
}

function getField(obj, path) {
  let cur = obj;
  for (const part of path.split('.')) {
    if (cur == null || typeof cur !== 'object') return undefined;
    cur = cur[part];
  }
  return cur;
}

function setFieldPath(obj, path, value, now) {
  const parts = path.split('.');
  let cur = obj;
  for (let i = 0; i < parts.length - 1; i++) {
    if (!cur[parts[i]] || typeof cur[parts[i]] !== 'object' || Array.isArray(cur[parts[i]])) cur[parts[i]] = {};
    cur = cur[parts[i]];
  }
  const last = parts.at(-1);
  if (value instanceof Sentinel) {
    if (value.kind === DELETE) delete cur[last];
    else cur[last] = resolveSentinel(cur[last], value, now);
  } else cur[last] = stripSentinels(value, now);
}

function cmp(a, b) {
  const rank = v => v === null ? 0 : typeof v === 'boolean' ? 1 : typeof v === 'number' ? 2 : v instanceof Timestamp ? 3 : typeof v === 'string' ? 4 : 5;
  const ra = rank(a); const rb = rank(b);
  if (ra !== rb) return ra - rb;
  if (a instanceof Timestamp) return a.toMillis() - b.toMillis();
  if (a < b) return -1;
  if (a > b) return 1;
  return 0;
}

const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// ---------------------------------------------------------------- references
class DocumentSnapshot {
  constructor(ref, stored) {
    this.ref = ref; this.id = ref.id; this._stored = stored;
    this.exists = Boolean(stored);
    this.updateTime = stored ? Timestamp.fromMillis(stored.updatedAt) : undefined;
    this.createTime = stored ? Timestamp.fromMillis(stored.createdAt) : undefined;
  }
  data() { return this._stored ? clone(this._stored.data) : undefined; }
  get(field) { return this._stored ? clone(getField(this._stored.data, field)) : undefined; }
}

class QuerySnapshot {
  constructor(query, docs) { this.query = query; this.docs = docs; this.size = docs.length; this.empty = docs.length === 0; }
  forEach(fn) { this.docs.forEach(fn); }
}

class Query {
  constructor(db, path, filters = [], orders = [], lim = null) {
    this.firestore = db; this._path = path; this._filters = filters; this._orders = orders; this._limit = lim;
  }
  where(field, op, value) {
    const allowed = ['==', '!=', '<', '<=', '>', '>=', 'array-contains', 'in', 'not-in', 'array-contains-any'];
    if (!allowed.includes(op)) throw new Error(`Unsupported operator ${op}`);
    if (value === undefined) throw new Error('Function Query.where() requires a valid third argument, but it was undefined.');
    return new Query(this.firestore, this._path, [...this._filters, { field, op, value: clone(value) }], this._orders, this._limit);
  }
  orderBy(field, dir = 'asc') { return new Query(this.firestore, this._path, this._filters, [...this._orders, { field, dir }], this._limit); }
  limit(n) { return new Query(this.firestore, this._path, this._filters, this._orders, n); }
  _run() {
    const db = this.firestore;
    const docs = [];
    const group = this._path.startsWith('**/') ? this._path.slice(3) : null;
    const paths = group
      ? [...db._children].filter(([key]) => key.split('/').at(-1) === group).flatMap(([, set]) => [...set])
      : db._children.get(this._path) || [];
    for (const path of paths) {
      const stored = db._docs.get(path);
      if (!stored) continue;
      if (this._filters.every(f => match(stored.data, f)) && this._orders.every(o => getField(stored.data, o.field) !== undefined)) {
        docs.push([path, stored]);
      }
    }
    docs.sort((a, b) => {
      for (const o of this._orders) {
        const c = cmp(getField(a[1].data, o.field), getField(b[1].data, o.field));
        if (c) return o.dir === 'desc' ? -c : c;
      }
      return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0;
    });
    const limited = this._limit == null ? docs : docs.slice(0, this._limit);
    return limited.map(([path, stored]) => ({ path, stored, version: stored.version }));
  }
  _snapshot(rows) {
    return new QuerySnapshot(this, rows.map(r => new DocumentSnapshot(this.firestore.doc(r.path), r.stored)));
  }
  async get() {
    await this.firestore.hop();
    this.firestore.stats.reads++;
    return this._snapshot(this._run());
  }
}

function match(data, { field, op, value }) {
  const v = getField(data, field);
  if (v === undefined) return false;
  switch (op) {
    case '==': return eq(v, value);
    case '!=': return !eq(v, value);
    case '<': return cmp(v, value) < 0 && typeof v === typeof value;
    case '<=': return cmp(v, value) <= 0 && typeof v === typeof value;
    case '>': return cmp(v, value) > 0 && typeof v === typeof value;
    case '>=': return cmp(v, value) >= 0 && typeof v === typeof value;
    case 'array-contains': return Array.isArray(v) && v.some(x => eq(x, value));
    case 'array-contains-any': return Array.isArray(v) && v.some(x => value.some(y => eq(x, y)));
    case 'in': return value.some(x => eq(x, v));
    case 'not-in': return !value.some(x => eq(x, v));
    default: return false;
  }
}

class CollectionReference extends Query {
  constructor(db, path) {
    super(db, path);
    this.path = path;
    this.id = path.split('/').at(-1);
  }
  get parent() {
    const parts = this.path.split('/');
    return parts.length > 1 ? this.firestore.doc(parts.slice(0, -1).join('/')) : null;
  }
  doc(id) {
    if (id === undefined) id = this.firestore.autoId();
    if (typeof id !== 'string' || !id || id.includes('/')) throw new Error(`Invalid document id "${id}"`);
    return new DocumentReference(this.firestore, `${this.path}/${id}`);
  }
  async add(data) {
    const ref = this.doc();
    await ref.create(data);
    return ref;
  }
}

class DocumentReference {
  constructor(db, path) {
    const parts = path.split('/');
    if (parts.length % 2 !== 0) throw new Error(`Invalid document path ${path}`);
    this.firestore = db; this.path = path; this.id = parts.at(-1);
  }
  get parent() { return new CollectionReference(this.firestore, this.path.split('/').slice(0, -1).join('/')); }
  collection(name) { return new CollectionReference(this.firestore, `${this.path}/${name}`); }
  isEqual(o) { return o instanceof DocumentReference && o.path === this.path; }
  async get() { await this.firestore.hop(); this.firestore.stats.reads++; return this.firestore._snap(this.path); }
  async set(data, options) { const b = this.firestore.batch(); b.set(this, data, options); await b.commit(); }
  async update(...args) { const b = this.firestore.batch(); b.update(this, ...args); await b.commit(); }
  async create(data) { const b = this.firestore.batch(); b.create(this, data); await b.commit(); }
  async delete() { const b = this.firestore.batch(); b.delete(this); await b.commit(); }
  async listCollections() {
    const names = new Set();
    for (const p of this.firestore._docs.keys()) {
      if (p.startsWith(`${this.path}/`)) names.add(p.slice(this.path.length + 1).split('/')[0]);
    }
    return [...names].map(n => this.collection(n));
  }
}

// ---------------------------------------------------------------- writes
function buildWrite(kind, ref, args) {
  if (!(ref instanceof DocumentReference)) throw new Error(`${kind}() requires a DocumentReference`);
  if (kind === 'delete') return { kind, path: ref.path };
  if (kind === 'update') {
    let fields;
    if (typeof args[0] === 'string') {
      fields = {};
      for (let i = 0; i < args.length; i += 2) fields[args[i]] = args[i + 1];
    } else fields = args[0];
    if (!fields || typeof fields !== 'object' || !Object.keys(fields).length) throw new Error('update() requires at least one field');
    const enc = {};
    for (const k of Object.keys(fields)) enc[k] = encode(fields[k], k, { allowDelete: true });
    return { kind, path: ref.path, data: enc };
  }
  const data = args[0];
  if (!data || typeof data !== 'object' || Array.isArray(data) || !isPlain(data)) {
    throw new Error(`Value for argument "data" is not a valid Firestore document. Input is not a plain JavaScript object.`);
  }
  const options = args[1] || {};
  const merge = kind === 'set' && (options.merge === true || Array.isArray(options.mergeFields));
  return { kind, path: ref.path, data: encode(data, '', { allowDelete: merge }), merge };
}

class WriteBatch {
  constructor(db) { this._db = db; this._writes = []; this._committed = false; }
  create(ref, data) { this._writes.push(buildWrite('create', ref, [data])); return this; }
  set(ref, data, options) { this._writes.push(buildWrite('set', ref, [data, options])); return this; }
  update(ref, ...args) { this._writes.push(buildWrite('update', ref, args)); return this; }
  delete(ref) { this._writes.push(buildWrite('delete', ref, [])); return this; }
  async commit() {
    if (this._committed) throw new Error('Cannot modify a WriteBatch that has been committed.');
    this._committed = true;
    await this._db.hop();
    this._db._apply(this._writes);
    return this._writes.map(() => ({ writeTime: Timestamp.now() }));
  }
}

class Transaction {
  constructor(db) {
    this._db = db; this._reads = new Map(); this._queries = []; this._writes = [];
  }
  _checkReadAllowed() {
    if (this._writes.length) throw new Error('Firestore transactions require all reads to be executed before all writes.');
  }
  async get(target) {
    this._checkReadAllowed();
    const db = this._db;
    await db.hop();
    this._checkReadAllowed();
    db.stats.reads++;
    let out;
    if (target instanceof DocumentReference) {
      out = this._readDoc(target);
    } else if (target instanceof Query) {
      const rows = target._run();
      this._queries.push({ query: target, sig: rows.map(r => [r.path, r.version]) });
      for (const r of rows) this._recordRead(r.path, r.version);
      out = target._snapshot(rows);
    } else throw new Error('Transaction.get() requires a DocumentReference or Query');
    await db.hop();
    return out;
  }
  async getAll(...refs) {
    if (refs.length && !(refs.at(-1) instanceof DocumentReference)) refs = refs.slice(0, -1); // read options
    if (!refs.length) throw new Error('getAll() requires at least one document');
    this._checkReadAllowed();
    const db = this._db;
    await db.hop();
    this._checkReadAllowed();
    db.stats.reads += refs.length;
    const out = refs.map(ref => this._readDoc(ref));
    await db.hop();
    return out;
  }
  _readDoc(ref) {
    const stored = this._db._docs.get(ref.path);
    this._recordRead(ref.path, this._db._version(ref.path));
    return new DocumentSnapshot(ref, stored);
  }
  _recordRead(path, version) {
    if (!this._reads.has(path)) this._reads.set(path, version);
    else if (this._reads.get(path) !== version) this._reads.set(path, -1); // re-read saw a different version -> stale
  }
  create(ref, data) { this._writes.push(buildWrite('create', ref, [data])); return this; }
  set(ref, data, options) { this._writes.push(buildWrite('set', ref, [data, options])); return this; }
  update(ref, ...args) { this._writes.push(buildWrite('update', ref, args)); return this; }
  delete(ref) { this._writes.push(buildWrite('delete', ref, [])); return this; }
  _valid() {
    const db = this._db;
    if (db.unsafe) return true; // self-test mode: lost-update anomalies allowed
    for (const [path, version] of this._reads) if (db._version(path) !== version) return false;
    for (const q of this._queries) {
      const now = q.query._run().map(r => [r.path, r.version]);
      if (!eq(now, q.sig)) return false;
    }
    return true;
  }
}

// ---------------------------------------------------------------- database
class FakeFirestore {
  constructor({ rand = Math.random, maxHops = 3, maxAttempts = 5 } = {}) {
    this.rand = rand; this.maxHops = maxHops; this.maxAttempts = maxAttempts;
    this.unsafe = Boolean(process.env.RACE_UNSAFE_TX); // harness self-test: disable conflict detection
    this.reset();
  }
  reset(rand) {
    if (rand) this.rand = rand;
    this._docs = new Map(); // path -> { data, version, createdAt, updatedAt }
    this._versions = new Map(); // path -> last version (survives deletes)
    this._children = new Map(); // collectionPath -> Set(docPath)
    this._seq = 0;
    this.stats = { reads: 0, commits: 0, txRetries: 0, txAborted: 0, txStaleThrows: 0, batches: 0 };
  }
  autoId() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    let id = '';
    for (let i = 0; i < 20; i++) id += chars[Math.floor(this.rand() * chars.length)];
    return id;
  }
  async hop(max = this.maxHops) {
    const n = Math.floor(this.rand() * (max + 1));
    for (let i = 0; i < n; i++) await new Promise(setImmediate);
  }
  collection(path) {
    if (path.split('/').length % 2 !== 1) throw new Error(`Invalid collection path ${path}`);
    return new CollectionReference(this, path);
  }
  doc(path) { return new DocumentReference(this, path); }
  collectionGroup(name) { return new Query(this, `**/${name}`); }
  batch() { this.stats.batches++; return new WriteBatch(this); }
  bulkWriter() {
    const pending = [];
    return {
      create: (ref, d) => { pending.push(buildWrite('create', ref, [d])); return Promise.resolve(); },
      set: (ref, d, o) => { pending.push(buildWrite('set', ref, [d, o])); return Promise.resolve(); },
      update: (ref, d) => { pending.push(buildWrite('update', ref, [d])); return Promise.resolve(); },
      delete: ref => { pending.push(buildWrite('delete', ref, [])); return Promise.resolve(); },
      flush: async () => { for (const w of pending.splice(0)) { await this.hop(); this._apply([w]); } },
      close: async () => { for (const w of pending.splice(0)) { await this.hop(); this._apply([w]); } },
      onWriteError() {}, onWriteResult() {},
    };
  }
  async recursiveDelete(ref) {
    const prefix = `${ref.path}/`;
    const paths = [...this._docs.keys()].filter(p => p === ref.path || p.startsWith(prefix));
    for (const p of paths) { await this.hop(); this._apply([{ kind: 'delete', path: p }]); }
  }
  async getAll(...refs) { await this.hop(); return refs.map(r => this._snap(r.path)); }
  async terminate() {}
  async listCollections() {
    return [...new Set([...this._docs.keys()].map(p => p.split('/')[0]))].map(n => this.collection(n));
  }

  async runTransaction(fn, options = {}) {
    const maxAttempts = options.maxAttempts ?? this.maxAttempts;
    let lastError = null;
    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      if (attempt > 1) { this.stats.txRetries++; await this.hop(this.maxHops * attempt); }
      const tx = new Transaction(this);
      let result;
      try {
        result = await fn(tx);
      } catch (error) {
        // An error raised while looking at an inconsistent (stale) view is a
        // consequence of the optimistic emulation: retry as Firestore would
        // never have shown that view. Errors on a consistent view propagate.
        if (!error?.fake && !tx._valid() && !/require all reads/.test(error?.message)) {
          this.stats.txStaleThrows++;
          lastError = new FirestoreError(10, 'ABORTED', 'Transaction contention (stale view raised an error).');
          continue;
        }
        throw error;
      }
      await this.hop();
      // ---- commit: validate + apply synchronously (atomic) ----
      if (!tx._valid()) {
        lastError = new FirestoreError(10, 'ABORTED', 'Too much contention on these documents. Please try again.');
        continue;
      }
      this._apply(tx._writes); // may throw ALREADY_EXISTS / NOT_FOUND (not retried, like Firestore)
      return result;
    }
    this.stats.txAborted++;
    throw lastError;
  }

  _version(path) { return this._versions.get(path) || 0; }
  _snap(path) { return new DocumentSnapshot(this.doc(path), this._docs.get(path)); }

  // Applies a list of writes atomically: either every write succeeds or nothing changes.
  _apply(writes) {
    const now = Date.now();
    const staged = new Map(); // path -> stored | null
    const current = path => (staged.has(path) ? staged.get(path) : this._docs.get(path) || null);
    for (const w of writes) {
      const cur = current(w.path);
      if (w.kind === 'create' && cur) throw new FirestoreError(6, 'ALREADY_EXISTS', `Document already exists: ${w.path}`);
      if (w.kind === 'update' && !cur) throw new FirestoreError(5, 'NOT_FOUND', `No document to update: ${w.path}`);
      if (w.kind === 'delete') { staged.set(w.path, null); continue; }
      let data;
      if (w.kind === 'update') {
        data = clone(cur.data);
        for (const k of Object.keys(w.data)) setFieldPath(data, k, w.data[k], now);
      } else if (w.kind === 'set' && w.merge && cur) {
        data = applyFields(clone(cur.data), w.data, true, now);
      } else {
        data = applyFields({}, w.data, false, now);
      }
      staged.set(w.path, { data, createdAt: cur?.createdAt ?? now, updatedAt: now });
    }
    this.stats.commits++;
    for (const [path, stored] of staged) {
      const version = ++this._seq;
      this._versions.set(path, version);
      const parent = path.split('/').slice(0, -1).join('/');
      if (stored) {
        stored.version = version;
        this._docs.set(path, stored);
        if (!this._children.has(parent)) this._children.set(parent, new Set());
        this._children.get(parent).add(path);
      } else {
        this._docs.delete(path);
        this._children.get(parent)?.delete(path);
      }
    }
  }

  // ---- raw helpers for the harness (bypass hops / transactions) ----
  raw(path) { const s = this._docs.get(path); return s ? clone(s.data) : null; }
  rawList(collectionPath) {
    return [...(this._children.get(collectionPath) || [])].map(p => ({ id: p.split('/').at(-1), path: p, data: clone(this._docs.get(p).data) }));
  }
  rawWrite(path, data) { this._apply([{ kind: 'set', path, data: encode(data, '', {}) }]); }
}

// ---------------------------------------------------------------- functions/admin fakes
class HttpsError extends Error {
  constructor(code, message, details) { super(message); this.code = code; this.details = details; this.httpsError = true; }
}

function makeFunctionsFake() {
  const https = {
    HttpsError,
    onCall(handler) {
      const run = (data, context) => handler(data, context);
      run.run = run;
      run.__trigger = 'callable';
      return run;
    },
    onRequest(handler) { return handler; },
  };
  const pubsub = {
    schedule() {
      const builder = {
        timeZone: () => builder, retryConfig: () => builder,
        onRun(fn) { const run = ctx => fn(ctx || {}); run.run = run; return run; },
      };
      return builder;
    },
  };
  const fns = { https, pubsub, logger: console, config: () => ({}), region: () => fns, runWith: () => fns };
  return fns;
}

function makeAdminFakes(db) {
  const deletedUsers = [];
  const auth = {
    deletedUsers,
    async deleteUser(uid) { await db.hop(); deletedUsers.push(uid); },
    async getUser(uid) { return { uid }; },
    async setCustomUserClaims() {},
    async updateUser() {},
  };
  const firestoreFn = Object.assign(() => db, { FieldValue, Timestamp });
  const admin = {
    initializeApp() { return { name: '[DEFAULT]' }; },
    apps: [], app: () => ({ delete: async () => {} }),
    firestore: firestoreFn, auth: () => auth, credential: { applicationDefault: () => ({}) },
  };
  return {
    'firebase-admin': admin,
    'firebase-admin/app': { initializeApp: admin.initializeApp, getApp: admin.app, getApps: () => [] },
    'firebase-admin/firestore': { FieldValue, Timestamp, getFirestore: () => db },
    'firebase-admin/auth': { getAuth: () => auth },
    auth,
  };
}

// Redirects require() of firebase-admin/* and firebase-functions/* to the fakes.
function installModuleMocks(db) {
  const Module = require('node:module');
  const admin = makeAdminFakes(db);
  const fns = makeFunctionsFake();
  const mocks = {
    'firebase-functions': fns, 'firebase-functions/v1': fns,
    'firebase-admin': admin['firebase-admin'], 'firebase-admin/app': admin['firebase-admin/app'],
    'firebase-admin/firestore': admin['firebase-admin/firestore'], 'firebase-admin/auth': admin['firebase-admin/auth'],
  };
  const original = Module._load;
  Module._load = function load(request, parent, isMain) {
    if (Object.prototype.hasOwnProperty.call(mocks, request)) return mocks[request];
    if (/^firebase-(admin|functions)(\/|$)/.test(request)) throw new Error(`Unmocked firebase module requested: ${request}`);
    return original.call(this, request, parent, isMain);
  };
  return { functions: fns, auth: admin.auth, restore: () => { Module._load = original; } };
}

module.exports = {
  FakeFirestore, FieldValue, Timestamp, HttpsError, FirestoreError, installModuleMocks, makeFunctionsFake, clone,
};
