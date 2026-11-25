// Makes everything secret a club's database and Railway need, in one go, OUTSIDE the repo.
//
// A NEW club (empty database, after baseline.sql and seed.sql):
//   node supabase/baseline/new-club-kit.mjs <slug> --admin-name "Full Name" --admin-login <phone-or-email>
//
// A club whose database ALREADY EXISTS and has its people (O House), moving to a new Railway:
//   node supabase/baseline/new-club-kit.mjs <slug> --keys-only [--new-db-key]
//   Only new gateway keys and a new sign-in key: no first Admin. The database signing key
//   already imported in that project is reused (copy it from the old Railway's CLUBS entry),
//   unless --new-db-key asks for a fresh one to import.
//
//   (run from o-house-api, which has bcryptjs installed)
//   slug           ohouse | ryze | kode  (must match tenant.dart and lib/brand.ts)
//   --admin-login  an Egyptian mobile (01012345678) or an email: the club's first Admin
//
// Writes to %USERPROFILE%\o-house-club-kits\<slug>\ (never into git):
//   club-setup.sql        run in the club's SQL Editor (a new club: after baseline.sql and
//                         seed.sql): the two gateway-key hashes, the Data API gate, and for a
//                         new club the first Admin
//   db-signing-key.json   (new club, or --new-db-key) paste into Supabase -> Project Settings ->
//                         JWT Keys -> import, as a standby key
//   railway-values.txt    the values for the club's Railway API and portal services
//   first-admin.txt       (new club) the first Admin's sign-in and temporary password
//
// Prints only file paths, never a secret. Refuses to overwrite an existing kit.

import { createHash, generateKeyPairSync, randomBytes, randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import bcrypt from 'bcryptjs';

const BCRYPT_COST = 12; // src/auth/logins.ts
const SLUGS = { ohouse: 'OHOUSE', ryze: 'RYZE', kode: 'KODE' };
const NAMES = {
  ohouse: { en: 'O House', ar: 'أو هاوس' },
  ryze: { en: 'RYZE House', ar: 'رايز هاوس' },
  kode: { en: 'KODE House', ar: 'كود هاوس' },
};

function arg(name) {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
}
const flag = (name) => process.argv.includes(name);

// Same rule as parseLogin() in src/auth/logins.ts.
function parseLogin(typed) {
  const v = String(typed ?? '').trim();
  if (v.includes('@')) {
    const email = v.toLowerCase();
    return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? { email } : null;
  }
  const digits = v.replace(/\D/g, '').replace(/^20/, '').replace(/^0/, '');
  return digits.length === 10 ? { phone: `+20${digits}` } : null;
}

const sqlText = (s) => (s == null ? 'null' : `'${String(s).replace(/'/g, "''")}'`);
const sha256 = (s) => createHash('sha256').update(s).digest('hex');
const gatewayKey = () => randomBytes(32).toString('base64url');
const ecJwk = () => generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey.export({ format: 'jwk' });

const USAGE = `Usage:
  new club:        node supabase/baseline/new-club-kit.mjs <ohouse|ryze|kode> --admin-name "Full Name" --admin-login <01xxxxxxxxx or email>
  existing club:   node supabase/baseline/new-club-kit.mjs <ohouse|ryze|kode> --keys-only [--new-db-key]`;

const slug = process.argv[2];
const keysOnly = flag('--keys-only');
const newDbKey = !keysOnly || flag('--new-db-key');
const adminName = arg('--admin-name');
const login = parseLogin(arg('--admin-login'));
if (!SLUGS[slug] || (!keysOnly && (!adminName || !login))) {
  console.error(USAGE);
  process.exit(1);
}
if (keysOnly && (adminName || arg('--admin-login'))) {
  console.error('--keys-only makes no Admin: leave out --admin-name and --admin-login.\n' + USAGE);
  process.exit(1);
}

const dir = join(homedir(), 'o-house-club-kits', slug);
if (existsSync(dir)) {
  console.error(`A kit already exists at ${dir}. Delete it first if you really want new keys.`);
  process.exit(1);
}
mkdirSync(dir, { recursive: true });

const apiGateway = gatewayKey(); // CLUBS.<slug>.gatewayKey (the API's Data API calls)
const portalGateway = gatewayKey(); // PORTAL_GATEWAY_KEY on the API = OHOUSE_GATEWAY_KEY on the portal
const apiJwtKey = ecJwk();
const dbSigningKey = newDbKey ? { ...ecJwk(), kid: randomUUID(), alg: 'ES256' } : null;

let adminSql = '';
let firstAdmin = null;
if (!keysOnly) {
  const adminPassword = randomBytes(12).toString('base64url'); // 16 characters
  const adminHash = bcrypt.hashSync(adminPassword, BCRYPT_COST);
  const adminId = randomUUID();
  adminSql = `
-- 2. The club's first Admin. Signs in with the login and temporary password in
--    first-admin.txt; then adds every other person on the portal's Staff screen.
insert into public.profiles (id, name, email, phone, role_id, must_change_password)
select '${adminId}', ${sqlText(adminName)}, ${sqlText(login.email ?? '')}, ${sqlText(login.phone ?? null)}, r.id, false
from public.roles r where r.key = 'admin';

insert into public.user_logins (user_id, phone, email, password_hash)
values ('${adminId}', ${sqlText(login.phone ?? null)}, ${sqlText(login.email ?? null)}, '${adminHash}');
`;
  firstAdmin = `First Admin for ${slug}. SECRET: hand over in person or through a password manager.
Name:     ${adminName}
Sign in:  ${login.phone ?? login.email}
Password: ${adminPassword}
`;
}

const setupSql = `-- club-setup.sql for ${slug}${keysOnly ? ' (keys only: an existing database)' : ''}: run ONCE in
-- this club's Supabase SQL Editor${keysOnly ? '' : ', after baseline.sql and seed.sql'}. Holds no secret that works
-- elsewhere: only key hashes${keysOnly ? '' : ' and a password hash'}.

begin;

-- 1. The two keys allowed through the Data API gate (only their SHA-256 is stored).
insert into private.gateway_keys (key_sha256, label) values
  ('${sha256(apiGateway)}', 'railway api (${slug})'),
  ('${sha256(portalGateway)}', 'railway portal (${slug})')
on conflict do nothing;
${adminSql}
commit;

-- 3. The Data API gate on: from now on only this club's API and portal reach the
--    database. (After step 1, or the API is locked out. Already on? Harmless.)
alter role authenticator set pgrst.db_pre_request = 'private.require_gateway_key';
notify pgrst, 'reload config';
${
  keysOnly
    ? `
-- Later, once the new Railway works and the old one is switched off: remove the
-- old deployments' keys, so only the new ones get through. List them with
--   select label, created_at from private.gateway_keys order by created_at;
-- and delete the old rows by label.
`
    : ''
}
-- Check: ${keysOnly ? 'the gateway keys, newest last.' : 'one Admin, two keys.'}
${
  keysOnly
    ? 'select label, created_at from private.gateway_keys order by created_at;'
    : `select (select count(*) from public.profiles) as profiles,
       (select count(*) from private.gateway_keys) as gateway_keys;`
}
`;

const clubsEntry = {
  [slug]: {
    code: SLUGS[slug],
    name: NAMES[slug],
    logoUrl: null,
    supabaseUrl: 'FILL: Project Settings -> Data API -> Project URL',
    publishableKey: 'FILL: Project Settings -> API Keys -> publishable key',
    secretKey: 'FILL: Project Settings -> API Keys -> new secret key named o-house-api',
    gatewayKey: apiGateway,
    bucket: 'checklist-media',
    hosts: [],
    apiJwtKey,
    dbSigningKey: dbSigningKey ?? 'FILL: the dbSigningKey already imported in this project (from the current Railway CLUBS entry)',
  },
};

const railway = `Railway values for ${slug}. SECRET: keep this folder off git, chats and email.
Fill the FILL fields in CLUBS from the club's Supabase project${
  dbSigningKey ? '' : ' (and the existing dbSigningKey)'
}, then paste.
Put the portal's own domain in "hosts". Add fcmServiceAccount and mail later
(see o-house-api/README.md -> Keys). No CLUB_ALIASES on a club's own Railway.

=== Service o-house-api ===
CLUBS=${JSON.stringify(clubsEntry)}
PORTAL_GATEWAY_KEY=${portalGateway}
PORTAL_DOMAIN=FILL

=== Service o-house-admin (portal) ===
OHOUSE_GATEWAY_KEY=\${{o-house-api.PORTAL_GATEWAY_KEY}}
OHOUSE_API_URL=http://o-house-api.railway.internal:FILL-PORT
CLUB_HOST=
CHROME_PATH=/usr/bin/chromium
`;

const files = { 'club-setup.sql': setupSql, 'railway-values.txt': railway };
if (dbSigningKey) files['db-signing-key.json'] = JSON.stringify(dbSigningKey, null, 2) + '\n';
if (firstAdmin) files['first-admin.txt'] = firstAdmin;
for (const [name, body] of Object.entries(files)) writeFileSync(join(dir, name), body);

console.log(`Kit for ${slug}${keysOnly ? ' (keys only)' : ''} written to ${dir}:`);
for (const name of Object.keys(files)) console.log(`  ${name}`);
console.log('Next: README.md in supabase/baseline, step by step.');
