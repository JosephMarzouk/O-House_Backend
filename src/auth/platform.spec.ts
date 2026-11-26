import { clientOf, isPortalServer, platformAllows } from './platform';

const req = (key?: string) => ({ header: (n: string) => (n === 'x-ohouse-portal-key' ? key : undefined) }) as any;

describe('platform access', () => {
  const saved = process.env.PORTAL_GATEWAY_KEY;
  afterEach(() => {
    process.env.PORTAL_GATEWAY_KEY = saved;
  });

  it('only the portal key makes a request the portal', () => {
    process.env.PORTAL_GATEWAY_KEY = 'portal-secret';
    expect(clientOf(req('portal-secret'))).toBe('portal');
    expect(clientOf(req('portal-secreT'))).toBe('app');
    expect(clientOf(req())).toBe('app');
    expect(clientOf(req('portal-secret-longer'))).toBe('app');
  });

  it('no key configured: nothing is the portal', () => {
    process.env.PORTAL_GATEWAY_KEY = '';
    expect(isPortalServer(req(''))).toBe(false);
    expect(clientOf(req('anything'))).toBe('app');
  });

  it('both / the matching client / a missing value allow; the other client does not', () => {
    expect(platformAllows('both', 'app')).toBe(true);
    expect(platformAllows('both', 'portal')).toBe(true);
    expect(platformAllows('app', 'app')).toBe(true);
    expect(platformAllows('app', 'portal')).toBe(false);
    expect(platformAllows('portal', 'app')).toBe(false);
    expect(platformAllows(null, 'portal')).toBe(true);
    expect(platformAllows(undefined, 'app')).toBe(true);
  });
});
