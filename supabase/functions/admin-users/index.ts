import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...corsHeaders, 'Content-Type': 'application/json' },
});
const emailForUsername = (username: string) => `${username.toLowerCase()}@k-erase-ai.invalid`;

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const anonKey = Deno.env.get('SUPABASE_ANON_KEY')!;
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
    const authHeader = req.headers.get('Authorization') || '';
    const token = authHeader.replace(/^Bearer\s+/i, '');
    if (!token) return json({ error: 'Authentication required' }, 401);

    const userClient = createClient(url, anonKey, { global: { headers: { Authorization: `Bearer ${token}` } } });
    const { data: { user }, error: authError } = await userClient.auth.getUser(token);
    if (authError || !user) return json({ error: 'Invalid session' }, 401);

    const admin = createClient(url, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });
    const { data: actor, error: actorError } = await admin.from('profiles').select('role,status,username').eq('id', user.id).single();
    if (actorError || actor?.role !== 'admin' || actor.status !== 'active') return json({ error: 'Admin permission required' }, 403);

    const body = await req.json();
    const action = String(body.action || '');
    const username = String(body.username || '').trim().toLowerCase();
    if (!/^[a-z0-9_]{3,24}$/.test(username)) return json({ error: 'Tên tài khoản không hợp lệ.' }, 400);

    if (action === 'create') {
      const password = String(body.password || '');
      if (password.length < 6) return json({ error: 'Mật khẩu phải có ít nhất 6 ký tự.' }, 400);
      const { data, error } = await admin.auth.admin.createUser({
        email: emailForUsername(username), password, email_confirm: true,
        user_metadata: { username },
      });
      if (error) return json({ error: error.message }, 400);
      const { error: profileError } = await admin.from('profiles').update({
        paid_bolts: Math.max(0, Number(body.paidBolts) || 0),
      }).eq('id', data.user.id);
      if (profileError) {
        await admin.auth.admin.deleteUser(data.user.id);
        return json({ error: profileError.message }, 500);
      }
      return json({ ok: true, username });
    }

    const { data: profile, error: profileError } = await admin.from('profiles').select('id').eq('username', username).single();
    if (profileError || !profile) return json({ error: 'Không tìm thấy tài khoản.' }, 404);

    if (action === 'set_password') {
      const password = String(body.password || '');
      if (password.length < 6) return json({ error: 'Mật khẩu phải có ít nhất 6 ký tự.' }, 400);
      const { error } = await admin.auth.admin.updateUserById(profile.id, { password });
      if (error) return json({ error: error.message }, 400);
      return json({ ok: true });
    }
    if (action === 'delete') {
      const { error } = await admin.auth.admin.deleteUser(profile.id);
      if (error) return json({ error: error.message }, 400);
      return json({ ok: true });
    }
    return json({ error: 'Unsupported action' }, 400);
  } catch (error) {
    return json({ error: error instanceof Error ? error.message : 'Unexpected server error' }, 500);
  }
});

