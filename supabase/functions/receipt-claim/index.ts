import { createClient } from 'npm:@supabase/supabase-js@2';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!;
const SERVICE_ROLE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const STORE_ORIGIN = 'https://dezel-store.vercel.app';
const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Vary': 'Origin',
};

const json = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' },
  });

const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, { auth: { persistSession: false } });
const encoder = new TextEncoder();

function normalizeCode(value: unknown): string | null {
  const code = String(value ?? '').normalize('NFKC').trim().replace(/\s+/g, ' ').toUpperCase();
  return code.length >= 3 && code.length <= 64 ? code : null;
}

function toHex(bytes: ArrayBuffer): string {
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

async function sha256(value: string): Promise<string> {
  return toHex(await crypto.subtle.digest('SHA-256', encoder.encode(value)));
}

async function hmac(token: string, code: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw', encoder.encode(token), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
  );
  return toHex(await crypto.subtle.sign('HMAC', key, encoder.encode(code)));
}

function base64Url(bytes: Uint8Array): string {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

function randomToken(): string {
  return base64Url(crypto.getRandomValues(new Uint8Array(32)));
}

async function requireAdmin(req: Request): Promise<{ email: string } | null> {
  const authorization = req.headers.get('Authorization') || '';
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return null;

  const { data, error } = await admin.auth.getUser(match[1]);
  const email = data?.user?.email?.trim().toLowerCase();
  if (error || !email) return null;

  const { data: row, error: adminError } = await admin
    .from('admins')
    .select('email')
    .eq('email', email)
    .maybeSingle();
  if (adminError || !row) return null;
  return { email };
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ ok: false, status: 'method_not_allowed' }, 405);

  let body: Record<string, unknown>;
  try {
    const value = await req.json();
    if (!value || typeof value !== 'object' || Array.isArray(value)) {
      return json({ ok: false, status: 'invalid_request' }, 400);
    }
    body = value as Record<string, unknown>;
  } catch {
    return json({ ok: false, status: 'invalid_request' }, 400);
  }

  try {
    if (body.action === 'claim') {
      const token = String(body.token ?? '');
      const code = normalizeCode(body.receipt_code);
      if (!/^[A-Za-z0-9_-]{40,60}$/.test(token) || !code) {
        return json({ ok: false, status: 'invalid' }, 400);
      }

      const tokenHash = await sha256(token);
      const codeMac = await hmac(token, code);
      const { data, error } = await admin.rpc('receipt_claim_redeem', {
        p_token_hash: tokenHash,
        p_code_mac: codeMac,
      });
      if (error) {
        console.error('Receipt redemption database failure:', error.message);
        return json({ ok: false, status: 'temporarily_unavailable' }, 503);
      }
      const status = String(data?.status || 'invalid');
      return json({ ok: status === 'success', status }, status === 'success' ? 200 : 400);
    }

    if (body.action === 'issue' || body.action === 'status') {
      const caller = await requireAdmin(req);
      if (!caller) return json({ ok: false, status: 'unauthorized' }, 401);

      const orderId = String(body.order_id ?? '');
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(orderId)) {
        return json({ ok: false, status: 'invalid_order' }, 400);
      }

      if (body.action === 'status') {
        const { data, error } = await admin.rpc('receipt_claim_status', { p_order_id: orderId });
        if (error) {
          console.error('Receipt status database failure:', error.message);
          return json({ ok: false, status: 'temporarily_unavailable' }, 503);
        }
        return json({ ok: true, ...data });
      }

      const code = normalizeCode(body.receipt_code);
      if (!code) return json({ ok: false, status: 'invalid_code' }, 400);

      const token = randomToken();
      const tokenHash = await sha256(token);
      const codeMac = await hmac(token, code);
      const { data, error } = await admin.rpc('receipt_claim_issue', {
        p_order_id: orderId,
        p_token_hash: tokenHash,
        p_code_mac: codeMac,
        p_issued_by: caller.email,
      });
      if (error) {
        console.error('Receipt issue database failure:', error.message);
        return json({ ok: false, status: 'temporarily_unavailable' }, 503);
      }
      if (data?.status !== 'issued') {
        const status = String(data?.status || 'issue_failed');
        return json({ ok: false, status }, 409);
      }

      return json({
        ok: true,
        status: 'issued',
        receipt_url: `${STORE_ORIGIN}/receipt/${token}`,
        expires_at: data.expires_at,
      });
    }

    return json({ ok: false, status: 'invalid_action' }, 400);
  } catch (error) {
    console.error('Receipt function unexpected failure:', error instanceof Error ? error.message : 'unknown');
    return json({ ok: false, status: 'temporarily_unavailable' }, 500);
  }
});
