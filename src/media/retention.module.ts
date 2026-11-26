import { Injectable, Logger, Module, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import type { SupabaseClient } from '@supabase/supabase-js';
import { Club } from '../clubs/clubs';
import { ClubsService } from '../clubs/clubs.module';
import { must } from '../common/upstream';
import { SystemClients } from '../notifications/notifications.module';

/**
 * Evidence retention (decided 26 Nov; PLAN.md "Pilot tickets, 26 Nov"). Once a
 * night, per club database:
 *   claim    claim_job_run('media_retention', today): one API per day, however
 *            many run on this database (Railway and a local one)
 *   list     claim_media_purge(200): photos and videos of finished checklists
 *            older than 90 days (never signatures, never an open checklist),
 *            and bucket files nobody points at that are over 7 days old
 *   remove   through the Storage API (deleting rows would leave the files)
 *   finish   finish_media_purge: the paths leave photo_paths, the items say
 *            "removed after 3 months", private.media_purge_log keeps a line
 *   tidy     purge_housekeeping: pushes done over 90 days ago, refresh tokens
 *            dead for over 30 days
 * At most MAX_BATCHES × BATCH files a night; the rest wait for the next.
 *
 *   RETENTION=on         the job runs (deletes for real)
 *   RETENTION=dry-run    logs what would go, deletes nothing, claims nothing
 *   (unset)              no job: off until someone turns it on on purpose,
 *                        so a deploy or a local API never deletes by surprise
 *   RETENTION_AT=HH:MM   Cairo time instead of 03:00 (testing)
 */

const TZ = 'Africa/Cairo';
const RUN_AT = process.env.RETENTION_AT ?? '03:00';
export const BATCH = 200;
export const MAX_BATCHES = 5;

export interface PurgeRow {
  path: string;
  bytes: number | null;
  reason: 'expired' | 'orphan';
}

/** Today's Cairo date once the clock has reached `at`; null before. */
export function dueDay(now: Date, at = '03:00'): string | null {
  const p = Object.fromEntries(
    new Intl.DateTimeFormat('en-US', {
      timeZone: TZ,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      hourCycle: 'h23',
    })
      .formatToParts(now)
      .map((x) => [x.type, x.value]),
  );
  return `${p.hour}:${p.minute}` < at ? null : `${p.year}-${p.month}-${p.day}`;
}

/** One club per database: an alias (CLUB_ALIASES) shares its base club's database and bucket. */
export function onePerDatabase(clubs: Club[]): Club[] {
  const seen = new Set<string>();
  return clubs.filter((c) => (seen.has(c.supabaseUrl) ? false : (seen.add(c.supabaseUrl), true)));
}

const mb = (bytes: number) => `${(bytes / 1e6).toFixed(1)} MB`;

/**
 * One night's run on one database. Returns what it did; throws on a database
 * or storage error (the next minute's tick tries again: the day isn't claimed
 * twice, so a failure after the claim waits for tomorrow, logged).
 */
export async function runRetention(
  db: SupabaseClient,
  bucket: string,
  day: string,
  opts: { dryRun?: boolean; log?: (line: string) => void } = {},
): Promise<{ claimed: boolean; removed: number; bytes: number; expired: number; orphans: number }> {
  const log = opts.log ?? (() => {});
  const out = { claimed: false, removed: 0, bytes: 0, expired: 0, orphans: 0 };

  if (opts.dryRun) {
    const rows = (must(await db.rpc('claim_media_purge', { p_limit: BATCH * MAX_BATCHES })) ?? []) as PurgeRow[];
    for (const r of rows) log(`dry run: would remove ${r.reason} ${r.path}`);
    log(`dry run: ${rows.length} files, ${mb(rows.reduce((n, r) => n + (r.bytes ?? 0), 0))}`);
    return out;
  }

  if (must(await db.rpc('claim_job_run', { p_job: 'media_retention', p_day: day })) !== true) return out;
  out.claimed = true;

  for (let i = 0; i < MAX_BATCHES; i++) {
    const rows = (must(await db.rpc('claim_media_purge', { p_limit: BATCH })) ?? []) as PurgeRow[];
    if (rows.length === 0) break;
    const { error } = await db.storage.from(bucket).remove(rows.map((r) => r.path));
    if (error) throw new Error(`storage remove: ${error.message}`);
    must(await db.rpc('finish_media_purge', { p_items: rows }));
    out.removed += rows.length;
    out.bytes += rows.reduce((n, r) => n + (r.bytes ?? 0), 0);
    out.expired += rows.filter((r) => r.reason === 'expired').length;
    out.orphans += rows.filter((r) => r.reason === 'orphan').length;
    if (rows.length < BATCH) break;
  }

  const tidy = must(await db.rpc('purge_housekeeping')) as { notifications: number; refresh_tokens: number } | null;
  log(
    `removed ${out.removed} files (${out.expired} over 3 months, ${out.orphans} unreferenced), ${mb(out.bytes)}; ` +
      `pruned ${tidy?.notifications ?? 0} old pushes, ${tidy?.refresh_tokens ?? 0} dead sign-ins`,
  );
  return out;
}

@Injectable()
export class RetentionService implements OnApplicationBootstrap, OnModuleDestroy {
  private readonly log = new Logger('Retention');
  private timer?: NodeJS.Timeout;
  private readonly busy = new Set<string>();
  /** The Cairo day each club already ran (or lost the claim) on this instance. */
  private readonly done = new Map<string, string>();

  constructor(
    private readonly clubs: ClubsService,
    private readonly system: SystemClients,
  ) {}

  onApplicationBootstrap() {
    const mode = process.env.RETENTION;
    if (mode !== 'on' && mode !== 'dry-run') return;
    const clubs = onePerDatabase(this.clubs.all());
    if (clubs.length === 0) return;
    this.timer = setInterval(() => clubs.forEach((c) => this.once(c.slug, () => this.tick(c))), 60_000);
    this.log.log(
      `evidence retention ${mode === 'on' ? 'on' : 'dry run'} for ${clubs.map((c) => c.slug).join(', ')} at ${RUN_AT} Cairo`,
    );
  }

  onModuleDestroy() {
    clearInterval(this.timer);
  }

  private once(key: string, run: () => Promise<void>) {
    if (this.busy.has(key)) return;
    this.busy.add(key);
    run()
      .catch((e) => this.log.warn(`[${key}] ${e instanceof Error ? e.message : String(e)}`))
      .finally(() => this.busy.delete(key));
  }

  async tick(club: Club, now = new Date()) {
    const day = dueDay(now, RUN_AT);
    if (!day || this.done.get(club.slug) === day) return;
    this.done.set(club.slug, day); // once a day per instance, success or failure
    await runRetention(this.system.for(club), club.bucket, day, {
      dryRun: process.env.RETENTION !== 'on',
      log: (line) => this.log.log(`[${club.slug}] ${line}`),
    });
  }
}

@Module({
  providers: [SystemClients, RetentionService],
})
export class RetentionModule {}
