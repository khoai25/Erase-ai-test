import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...corsHeaders, 'Content-Type': 'application/json' },
});

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  const url = Deno.env.get('SUPABASE_URL') || '';
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY') || '';
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
  const apiKey = Deno.env.get('GEMINI_API_KEY') || '';
  if (!url || !anonKey || !serviceKey) return json({ error: 'Supabase Edge Function chưa được cấu hình đầy đủ.' }, 503);
  if (!apiKey) return json({ error: 'Server chưa cấu hình GEMINI_API_KEY.' }, 503);

  let charged: { source: string; usage_log_id: string } | null = null;
  let userId: string | null = null;
  const serviceClient = createClient(url, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });

  const refundCharge = async () => {
    if (!charged || !userId) return;
    const debit = charged;
    charged = null; // Make this handler idempotent even if the refund call itself fails.
    try {
      const { error } = await serviceClient.rpc('refund_bolt_for_user', {
        p_user_id: userId,
        p_source: debit.source,
        p_usage_log_id: debit.usage_log_id,
      });
      if (error) console.error('Failed to refund failed AI operation:', error.message);
    } catch (refundError) {
      console.error('Refund request failed:', refundError);
    }
  };

  try {
    const authHeader = req.headers.get('Authorization') || '';
    const token = authHeader.replace(/^Bearer\s+/i, '');
    if (!token) return json({ error: 'Bạn cần đăng nhập.' }, 401);

    const userClient = createClient(url, anonKey, { global: { headers: { Authorization: `Bearer ${token}` } } });
    const { data: { user }, error: authError } = await userClient.auth.getUser(token);
    if (authError || !user) return json({ error: 'Phiên đăng nhập không hợp lệ.' }, 401);
    userId = user.id;

    const { data: profile, error: profileError } = await userClient
      .from('profiles').select('status').eq('id', user.id).single();
    if (profileError || profile?.status !== 'active') return json({ error: 'Tài khoản không hoạt động.' }, 403);

    const body = await req.json();
    const { imageBase64, maskBase64, prompt = '' } = body;
    if (typeof imageBase64 !== 'string' || typeof maskBase64 !== 'string' ||
        imageBase64.length < 100 || maskBase64.length < 100 ||
        imageBase64.length > 18_000_000 || maskBase64.length > 18_000_000) {
      return json({ error: 'Ảnh hoặc vùng mask không hợp lệ / quá lớn.' }, 400);
    }

    // Debit atomically before using Gemini. If Gemini fails, the server refunds this exact debit.
    const { data: charge, error: chargeError } = await userClient.rpc('consume_bolt', {
      p_prompt: String(prompt).slice(0, 1500),
    });
    if (chargeError) {
      const message = chargeError.message || 'Không thể trừ Sấm Sét.';
      const isEmpty = /not enough bolts/i.test(message);
      return json({ error: isEmpty ? 'Bạn đã hết Sấm Sét.' : message }, isEmpty ? 402 : 403);
    }
    if (!charge?.usage_log_id || !['free', 'paid'].includes(charge?.source)) {
      return json({ error: 'Không nhận được thông tin ghi nhận lượt sử dụng.' }, 500);
    }
    charged = { source: charge.source, usage_log_id: charge.usage_log_id };

    const instruction = prompt
      ? `Edit the first image ONLY inside the white masked region shown in the second black-and-white mask image. Replace the masked area seamlessly with: "${String(prompt).slice(0,1500)}". Keep everything outside the white mask completely identical to the original image.`
      : 'Perform professional photo inpainting on the first image. Completely remove any logo, watermark, or text inside the white masked region shown in the second black-and-white mask image. Reconstruct the background cleanly and seamlessly to match surrounding colors, lighting, and textures. Keep everything outside the white mask unchanged.';

    const endpoint = `https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image:generateContent?key=${apiKey}`;
    let response: Response | null = null;
    for (let attempt = 0; attempt < 3; attempt++) {
      response = await fetch(endpoint, {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          contents: [{ role: 'user', parts: [
            { text: instruction },
            { inlineData: { mimeType: 'image/png', data: imageBase64 } },
            { inlineData: { mimeType: 'image/png', data: maskBase64 } },
          ] }],
          generationConfig: { responseModalities: ['TEXT', 'IMAGE'] },
        }),
      });
      if (response.ok) break;
      if (attempt < 2) await new Promise(r => setTimeout(r, 800 * (2 ** attempt)));
    }
    if (!response?.ok) {
      const detail = response ? await response.text() : 'No response';
      await refundCharge();
      return json({ error: `Gemini request failed (${response?.status || 500}): ${detail.slice(0, 400)}` }, 502);
    }

    const result = await response.json();
    const part = result?.candidates?.[0]?.content?.parts?.find((p: any) => p.inlineData?.data);
    if (!part?.inlineData?.data) {
      await refundCharge();
      return json({ error: 'Gemini không trả về ảnh. Sấm Sét đã được hoàn lại.' }, 502);
    }

    // Keep the charge and usage log: Gemini returned a successfully generated image.
    charged = null;
    return json({ imageBase64: part.inlineData.data, mimeType: part.inlineData.mimeType || 'image/png' });
  } catch (error) {
    await refundCharge();
    return json({ error: error instanceof Error ? error.message : 'Unexpected server error' }, 500);
  }
});

