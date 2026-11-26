import { ForbiddenException } from '@nestjs/common';
import { timingSafeEqual } from 'node:crypto';
import type { Request } from 'express';

/**
 * Where a sign-in comes from. The portal's SERVER proves itself with its
 * gateway key (PORTAL_GATEWAY_KEY here, OHOUSE_GATEWAY_KEY on the portal), the
 * same proof GET /auth/db-token asks for. Anything else is the staff app: a
 * phone can't fake the key, so it can't pass for the portal.
 */
export type Client = 'portal' | 'app';

/** profiles.platform_access (migration 20261126…_pilot_tickets_nov). */
export type PlatformAccess = 'portal' | 'app' | 'both';

export function isPortalServer(req: Pick<Request, 'header'>): boolean {
  const sent = Buffer.from(req.header('x-ohouse-portal-key') ?? '');
  const want = Buffer.from(process.env.PORTAL_GATEWAY_KEY ?? '');
  return want.length > 0 && sent.length === want.length && timingSafeEqual(sent, want);
}

export const clientOf = (req: Pick<Request, 'header'>): Client => (isPortalServer(req) ? 'portal' : 'app');

/**
 * Both the per-user Access setting and the role must allow a sign-in; this is
 * the Access half (the role half is portal.view in the portal, staff_app.view
 * in the database). A missing value (a profile read before the migration)
 * allows, like 'both'.
 */
export function platformAllows(access: string | null | undefined, client: Client): boolean {
  return access == null || access === 'both' || access === client;
}

export const platformDenied = (client: Client) =>
  new ForbiddenException({
    code: 'PLATFORM_DENIED',
    message: client === 'portal' ? 'This account can only use the staff app' : 'This account can only use the portal',
  });
