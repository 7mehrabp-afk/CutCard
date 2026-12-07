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
    const token = authHeader.replace(/^Bearer\\s+/i, "");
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
    if (!["pending", "email_sent", "needs_signup_retry"].includes(request.status)) {
      return reply({ error: "وضعیت درخواست قابل تأیید نیست." }, 409);
    }

    const email = String(request.email || "").trim().toLowerCase();
    const requestPhone = String(request.phone || "").replace(/\\D/g, "");
    if (!email || requestPhone.length < 8) return reply({ error: "ایمیل یا شماره موبایل درخواست معتبر نیست." }, 400);

    let targetUserId: string | null = request.user_id || null;
    let targetUser: any = null;

    // Find an existing Auth account, including accounts beyond the first page.
    if (!targetUserId) {
      for (let page = 1; page <= 10; page++) {
        const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 1000 });
        if (error) return reply({ error: "بررسی حساب کاربر انجام نشد: " + error.message }, 500);
        targetUser = data.users.find((u) => (u.email || "").trim().toLowerCase() === email) || null;
        if (targetUser || data.users.length < 1000) break;
      }
      if (targetUser) {
        const registeredPhone = String(targetUser.user_metadata?.phone || "").replace(/\\D/g, "");
        if (!registeredPhone || registeredPhone !== requestPhone) {
          return reply({ error: "حسابی با این ایمیل پیدا شد، اما شماره موبایل آن با درخواست مطابقت ندارد. برای امنیت، تأیید انجام نشد." }, 403);
        }
        targetUserId = targetUser.id;
      } else {
        // No Auth account exists: create one with an undisclosed temporary password.
        // The user must use password recovery to choose their own password.
        const bytes = new Uint8Array(32);
        crypto.getRandomValues(bytes);
        const temporaryPassword = Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("") + "aA1!";
        const { data: created, error: createError } = await admin.auth.admin.createUser({
          email,
          password: temporaryPassword,
          email_confirm: true,
          user_metadata: { phone: request.phone, signup_source: "admin_approved_barber_request" },
        });
        if (createError || !created.user) {
          return reply({ error: "ساخت حساب انجام نشد: " + (createError?.message || "پاسخ نامعتبر از سرویس ورود") }, 400);
        }
        targetUserId = created.user.id;
      }
    }

    const { error: confirmError } = await admin.auth.admin.updateUserById(targetUserId, { email_confirm: true });
    if (confirmError) return reply({ error: "تأیید حساب انجام نشد: " + confirmError.message }, 400);

    const { data: updatedProfiles, error: profileUpdateError } = await admin.from("profiles")
      .update({ approval_status: "approved" })
      .eq("user_id", targetUserId)
      .select("user_id");
    if (profileUpdateError) {
      return reply({ error: "حساب ساخته شد، اما فعال‌سازی پروفایل انجام نشد: " + profileUpdateError.message + "؛ دوباره از پنل تلاش کن." }, 500);
    }
    if (!updatedProfiles?.length) {
      return reply({ error: "حساب ورود ساخته شد، اما پروفایل آرایشگر پیدا نشد. درخواست محفوظ است؛ برای اصلاح پروفایل باید ساختار جدول profiles بررسی شود." }, 500);
    }

    const { error: requestUpdateError } = await admin.from("barber_signup_requests")
      .update({ user_id: targetUserId, status: "approved", updated_at: new Date().toISOString() })
      .eq("id", requestId);
    if (requestUpdateError) return reply({ error: "حساب فعال شد، اما وضعیت درخواست ذخیره نشد: " + requestUpdateError.message }, 500);

    return reply({
      success: true,
      account_created: !request.user_id && !targetUser,
      message: "درخواست تأیید شد. اگر حساب تازه ساخته شده، کاربر باید در صفحه ورود با گزینه «بازیابی رمز» و همین ایمیل، رمز شخصی خودش را تعیین کند."
    });
  } catch (e) {
    console.error("approve-barber-signup error:", e);
    return reply({ error: e instanceof Error ? e.message : "خطای داخلی سرور." }, 500);
  }
});
