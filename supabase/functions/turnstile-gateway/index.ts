const APP_ORIGIN = "https://cutcard-app.github.io";
const corsHeaders = {
  "Access-Control-Allow-Origin": APP_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};

function json(body: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json; charset=utf-8" },
  });
}

async function rpc(name: string, args: Record<string, unknown>) {
  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) throw new Error("server_configuration_missing");

  const response = await fetch(`${url}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: {
      "apikey": serviceKey,
      "Authorization": `Bearer ${serviceKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(args),
  });

  const raw = await response.text();
  let data: unknown = null;
  try { data = raw ? JSON.parse(raw) : null; } catch { data = raw; }

  if (!response.ok) {
    const message = typeof data === "object" && data !== null && "message" in data
      ? String((data as { message: unknown }).message)
      : "rpc_failed";
    throw new Error(message);
  }
  return data;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    const origin = req.headers.get("origin");
    if (origin && origin !== APP_ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") return json({ ok: false, code: "method_not_allowed" }, 405);

  const origin = req.headers.get("origin");
  if (origin !== APP_ORIGIN) return json({ ok: false, code: "origin_not_allowed" }, 403);

  const secret = Deno.env.get("CLOUDFLARE_TURNSTILE_SECRET_KEY");
  if (!secret) return json({ ok: false, code: "captcha_not_configured" }, 503);

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ ok: false, code: "invalid_request" }, 400);
  }

  const action = body.action;
  const token = body.token;
  if ((action !== "signup" && action !== "recovery" && action !== "recovery_email_sent") ||
      typeof token !== "string" || token.length < 20 || token.length > 4096) {
    return json({ ok: false, code: "invalid_request" }, 400);
  }

  const form = new FormData();
  form.set("secret", secret);
  form.set("response", token);
  const forwardedFor = req.headers.get("x-forwarded-for");
  if (forwardedFor) form.set("remoteip", forwardedFor.split(",")[0].trim());

  let verification: { success?: boolean; hostname?: string; action?: string };
  try {
    const verifyResponse = await fetch(
      "https://challenges.cloudflare.com/turnstile/v0/siteverify",
      { method: "POST", body: form },
    );
    verification = await verifyResponse.json();
  } catch {
    return json({ ok: false, code: "captcha_verification_unavailable" }, 503);
  }

  if (!verification.success ||
      verification.hostname !== "cutcard-app.github.io" ||
      verification.action !== action) {
    return json({ ok: false, code: "captcha_failed" }, 400);
  }

  try {
    if (action === "recovery_email_sent") {
      const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
      const phone = typeof body.phone === "string" ? body.phone.trim() : "";
      if (!email || !phone) return json({ ok: false, code: "invalid_recovery_details" }, 400);
      await rpc("mark_password_recovery_email_sent", { p_email: email, p_phone: phone });
      return json({ ok: true });
    }

    if (action === "signup") {
      const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
      const phone = typeof body.phone === "string" ? body.phone.trim() : "";
      if (!email || !phone) return json({ ok: false, code: "invalid_signup_details" }, 400);

      const duplicate = await rpc("check_barber_signup_duplicate", {
        p_email: email,
        p_phone: phone,
      });
      if (duplicate === "unavailable") return json({ ok: false, code: "unavailable" });
      if (duplicate !== "available") return json({ ok: false, code: "invalid_signup_details" }, 400);

      const requestId = await rpc("record_barber_signup_request", {
        p_email: email,
        p_phone: phone,
      });
      return json({ ok: true, requestId });
    }

    const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
    const phone = typeof body.phone === "string" ? body.phone.trim() : "";
    if (!email || !phone) return json({ ok: false, code: "invalid_recovery_details" }, 400);

    await rpc("create_password_recovery_request", {
      p_email: email,
      p_phone: phone,
    });
    return json({ ok: true });
  } catch (error) {
    const message = error instanceof Error ? error.message : "request_failed";
    if (message.includes("signup_request_already_received")) {
      return json({ ok: false, code: "already_received" });
    }
    console.error("turnstile-gateway request failed:", message);
    return json({ ok: false, code: "request_failed" }, 500);
  }
});
