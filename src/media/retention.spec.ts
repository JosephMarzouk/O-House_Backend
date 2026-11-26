import { BATCH, dueDay, onePerDatabase, runRetention, type PurgeRow } from './retention.module';

const rows = (n: number, reason: PurgeRow['reason'] = 'expired'): PurgeRow[] =>
  Array.from({ length: n }, (_, i) => ({ path: `photos/a/${reason}-${i}.jpg`, bytes: 100, reason }));

/** A database whose claim_media_purge hands out the given batches in turn. */
function fakeDb(opts: { claimed?: boolean; batches?: PurgeRow[][]; removeError?: string } = {}) {
  const batches = [...(opts.batches ?? [])];
  const calls: string[] = [];
  const removed: string[][] = [];
  const finished: PurgeRow[][] = [];
  const rpc = jest.fn(async (fn: string, args?: any) => {
    calls.push(fn);
    if (fn === 'claim_job_run') return { data: opts.claimed ?? true, error: null };
    if (fn === 'claim_media_purge') return { data: args.p_limit > BATCH ? batches.flat() : (batches.shift() ?? []), error: null };
    if (fn === 'finish_media_purge') {
      finished.push(args.p_items);
      return { data: args.p_items.length, error: null };
    }
    if (fn === 'purge_housekeeping') return { data: { notifications: 3, refresh_tokens: 2 }, error: null };
    return { data: null, error: { message: `unexpected ${fn}` } };
  });
  const remove = jest.fn(async (paths: string[]) => {
    calls.push('remove');
    removed.push(paths);
    return { data: [], error: opts.removeError ? { message: opts.removeError } : null };
  });
  const db: any = { rpc, storage: { from: jest.fn(() => ({ remove })) } };
  return { db, calls, removed, finished, remove };
}

describe('evidence retention', () => {
  it('is due from 03:00 Cairo, and names the Cairo day', () => {
    // 00:59 UTC = 02:59 Cairo (UTC+2 in November)
    expect(dueDay(new Date('2026-11-26T00:59:00Z'))).toBeNull();
    expect(dueDay(new Date('2026-11-26T01:00:00Z'))).toBe('2026-11-26');
    // 22:30 UTC on the 25th is already the 26th in Cairo
    expect(dueDay(new Date('2026-11-25T22:30:00Z'), '00:15')).toBe('2026-11-26');
  });

  it('runs once per database: an alias shares its base club', () => {
    const c = (slug: string, url: string) => ({ slug, supabaseUrl: url }) as any;
    expect(onePerDatabase([c('ohouse', 'u1'), c('ryze', 'u1'), c('kode', 'u1'), c('other', 'u2')]).map((x) => x.slug)).toEqual([
      'ohouse',
      'other',
    ]);
  });

  it('removes from storage first, then finishes, then tidies; logs a summary', async () => {
    const f = fakeDb({ batches: [[...rows(3), ...rows(2, 'orphan')]] });
    const log: string[] = [];
    const r = await runRetention(f.db, 'checklist-media', '2026-11-26', { log: (l) => log.push(l) });
    expect(f.calls).toEqual(['claim_job_run', 'claim_media_purge', 'remove', 'finish_media_purge', 'purge_housekeeping']);
    expect(f.removed[0]).toHaveLength(5);
    expect(r).toMatchObject({ claimed: true, removed: 5, expired: 3, orphans: 2, bytes: 500 });
    expect(log[0]).toMatch(/removed 5 files \(3 over 3 months, 2 unreferenced\).*pruned 3 old pushes, 2 dead sign-ins/);
  });

  it('another API already ran today: nothing is listed or removed', async () => {
    const f = fakeDb({ claimed: false, batches: [rows(3)] });
    const r = await runRetention(f.db, 'checklist-media', '2026-11-26');
    expect(r.claimed).toBe(false);
    expect(f.calls).toEqual(['claim_job_run']);
  });

  it('works in batches and stops at the nightly cap', async () => {
    const f = fakeDb({ batches: Array.from({ length: 8 }, () => rows(BATCH)) });
    const r = await runRetention(f.db, 'checklist-media', '2026-11-26');
    expect(f.remove).toHaveBeenCalledTimes(5);
    expect(r.removed).toBe(5 * BATCH);
  });

  it('a storage error stops before the database is told the files are gone', async () => {
    const f = fakeDb({ batches: [rows(2)], removeError: 'boom' });
    await expect(runRetention(f.db, 'checklist-media', '2026-11-26')).rejects.toThrow('storage remove: boom');
    expect(f.finished).toHaveLength(0);
  });

  it('a dry run lists, and neither claims the day nor removes anything', async () => {
    const f = fakeDb({ batches: [rows(2), rows(1, 'orphan')] });
    const log: string[] = [];
    await runRetention(f.db, 'checklist-media', '2026-11-26', { dryRun: true, log: (l) => log.push(l) });
    expect(f.calls).toEqual(['claim_media_purge']);
    expect(f.remove).not.toHaveBeenCalled();
    expect(log.at(-1)).toBe('dry run: 3 files, 0.0 MB');
  });
});
