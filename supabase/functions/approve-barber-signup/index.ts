import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "https://cutcard-app.github.io",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  const reply = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  try {
    const authHeader = req.headers.get("Authorization") || "";
    const token = authHeader.replace(/^Bearer\s+/i, "");
    if (!token) return reply({ error: "ورود مدیر لازم است." }, 401);

    const url = Deno.env.get("SUPABASE_URL")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(url, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });
    const { data: userData, error: userError } = await admin.auth.getUser(token);
    if (userError || !userData.user) return reply({ error: "نشست مدیر معتبر نیست." }, 401);

    const { data: profile, error: profileError } = await admin
      .from("profiles").select("role").eq("user_id", userData.user.id).maybeSingle();
    if (profileError || profile?.role !== "super_admin") return reply({ error: "فقط مدیر کل اجازه تأیید دارد." }, 403);

    const body = await req.json();
    const requestId = body?.request_id;
    if (typeof requestId !== "string") return reply({ error: "شناسه درخواست نامعتبر است." }, 400);

    const { data: request, error: requestError } = await admin
      .from("barber_signup_requests").select("id,email,phone,user_id,status").eq("id", requestId).maybeSingle();
    if (requestError || !request) return reply({ error: "درخواست پیدا نشد." }, 404);
    let targetUserId = request.user_id;
    if (!targetUserId) {
      const { data: usersPage, error: usersError } = await admin.auth.admin.listUsers({ page: 1, perPage: 1000 });
      if (usersError) return reply({ error: "بررسی حساب کاربر انجام نشد." }, 500);
      const match = usersPage.users.find((u) => (u.email || "").toLowerCase() === request.email.toLowerCase());
      if (!match) return reply({ error: "برای این درخواست هنوز حسابی ساخته نشده؛ درخواست محفوظ است. فرد باید ثبت‌نام را با همین ایمیل تکمیل کند." }, 409);
      const registeredPhone = String(match.user_metadata?.phone || "").replace(/\\D/g, "");
      const requestPhone = String(request.phone || "").replace(/\\D/g, "");
      if (!registeredPhone || registeredPhone !== requestPhone) return reply({ error: "شماره ثبت‌شده با درخواست مطابقت ندارد." }, 403);
      targetUserId = match.id;
    }
    if (!["pending", "email_sent", "needs_signup_retry"].includes(request.status)) return reply({ error: "وضعیت درخواست قابل تأیید نیست." }, 409);

    const { error: confirmError } = await admin.auth.admin.updateUserById(targetUserId, { email_confirm: true });
    if (confirmError) return reply({ error: "تأیید حساب انجام نشد: " + confirmError.message }, 400);
    const { error: profileUpdateError } = await admin.from("profiles")
      .update({ approval_status: "approved" }).eq("user_id", targetUserId);
    if (profileUpdateError) return reply({ error: "ایمیل تأیید شد اما وضعیت آرایشگر به‌روزرسانی نشد؛ دوباره از پنل تلاش کن." }, 500);
    await admin.from("barber_signup_requests").update({ user_id: targetUserId, status: "approved", updated_at: new Date().toISOString() }).eq("id", requestId);
    return reply({ success: true, message: "حساب تأیید شد. کاربر اکنون می‌تواند با ایمیل و رمز خودش وارد شود." });
  } catch (e) {
    console.error(e);
    return reply({ error: "خطای داخلی سرور." }, 500);
  }
});
