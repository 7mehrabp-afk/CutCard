import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-cutcard-push-secret",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const publicKey = Deno.env.get("VAPID_PUBLIC_KEY") ?? "";
  if (req.method === "GET") return publicKey ? json({ publicKey }) : json({ error: "VAPID public key is not configured" }, 503);
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const expected = Deno.env.get("CUT_CARD_PUSH_SECRET") ?? "";
  if (!expected || req.headers.get("x-cutcard-push-secret") !== expected) return json({ error: "Unauthorized" }, 401);

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const privateKey = Deno.env.get("VAPID_PRIVATE_KEY") ?? "";
  const subject = Deno.env.get("VAPID_SUBJECT") ?? "mailto:admin@cutcard.app";
  if (!publicKey || !privateKey) return json({ error: "VAPID keys are not configured" }, 503);

  const body = await req.json().catch(() => null);
  const isGiftEvent = body?.event_type === "gift_received";
  if (!body?.shop_id || (isGiftEvent ? !body?.gift_card_id : (!body?.appointment_id || !["new_request", "confirmed", "reminder"].includes(body?.event_type)))) {
    return json({ error: "Invalid payload" }, 400);
  }
  const sb = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });

  // Gift cards are sent directly to the QR-card owner's registered push subscriptions.
  // Retry briefly because the database HTTP queue can dispatch before the issuing RPC transaction is fully visible.
  if (isGiftEvent) {
    let gift: any = null;
    for (let attempt = 0; attempt < 5; attempt++) {
      const result = await sb.from("gift_cards")
        .select("id,shop_id,customer_id,code,gift_type,amount,service_name,expires_at,status")
        .eq("id", body.gift_card_id).eq("shop_id", body.shop_id).maybeSingle();
      if (result.error) {
        console.error("Gift card lookup failed", result.error);
        return json({ error: "Gift card lookup failed" }, 500);
      }
      gift = result.data;
      if (gift) break;
      if (attempt < 4) await new Promise((resolve) => setTimeout(resolve, 300));
    }
    if (!gift || !gift.customer_id || gift.status !== "active" || (gift.expires_at && new Date(gift.expires_at).getTime() <= Date.now())) {
      return json({ error: "Active assigned gift card not found" }, 404);
    }
    const [{ data: customer, error: customerError }, { data: shop, error: shopError }] = await Promise.all([
      sb.from("customers").select("name,card_token").eq("id", gift.customer_id).eq("shop_id", body.shop_id).maybeSingle(),
      sb.from("shops").select("name").eq("id", body.shop_id).maybeSingle(),
    ]);
    if (customerError || shopError) {
      console.error("Gift recipient lookup failed", customerError ?? shopError);
      return json({ error: "Gift recipient lookup failed" }, 500);
    }
    if (!customer?.card_token) return json({ error: "Gift recipient card not found" }, 404);
    const { data: subscriptions, error: subError } = await sb
      .from("customer_push_subscriptions")
      .select("id,subscription")
      .eq("shop_id", body.shop_id)
      .eq("customer_id", gift.customer_id);
    if (subError) return json({ error: subError.message }, 500);

    const { data: templateRows, error: templateError } = await sb
      .from("notification_templates").select("template_key,title,body").eq("template_key", "customer_gift_received").limit(1);
    if (templateError) console.warn("Gift notification template unavailable; using built-in default", templateError);
    const saved = templateRows?.[0] as { title: string; body: string } | undefined;
    const expiry = gift.expires_at
      ? new Date(gift.expires_at).toLocaleDateString("fa-IR", { dateStyle: "long" })
      : "بدون تاریخ انقضا";
    const variables: Record<string, string> = {
      customer_name: customer.name ?? "مشتری عزیز",
      shop_name: shop?.name ?? "سالن",
      gift_code: gift.code,
      gift_amount: gift.gift_type === "credit" ? new Intl.NumberFormat("fa-IR").format(Number(gift.amount ?? 0)) + " تومان" : "",
      gift_service: gift.gift_type === "service" ? (gift.service_name ?? "خدمت هدیه") : "",
      expiry_date: expiry,
    };
    const fallback = {
      title: "🎁 وای! یه کارت هدیه برات اومده!",
      body: "تبریک {{customer_name}}! 🎉 یه هدیه ویژه از {{shop_name}} دریافت کردی؛ هر وقت خواستی می‌تونی ازش استفاده کنی. 🎁✨",
    };
    const fill = (value: string) => {
      let output = String(value);
      for (const [key, replacement] of Object.entries(variables)) {
        output = output.replaceAll("{{" + key + "}}", replacement).replaceAll("{{ " + key + " }}", replacement).replaceAll("{" + key + "}", replacement);
      }
      return output;
    };
    const message = { title: fill(saved?.title ?? fallback.title), body: fill(saved?.body ?? fallback.body) };
    webpush.setVapidDetails(subject, publicKey, privateKey);
    let sent = 0, removed = 0;
    for (const sub of subscriptions ?? []) {
      try {
        await webpush.sendNotification(sub.subscription, JSON.stringify({
          title: message.title,
          body: message.body,
          tag: "cutcard-customer-gift-" + gift.id,
          url: "./cloud.html?card=" + encodeURIComponent(customer.card_token),
        }));
        sent++;
      } catch (error) {
        const status = (error as { statusCode?: number }).statusCode;
        if (status === 404 || status === 410) {
          await sb.from("customer_push_subscriptions").delete().eq("id", sub.id);
          removed++;
        } else console.error("Customer gift push send failed", error);
      }
    }
    return json({ sent, removed, event_type: "gift_received", no_subscription: !subscriptions?.length });
  }

  const { data: appointment, error: appointmentError } = await sb
    .from("appointments")
    .select("id,shop_id,customer_id,service_name,starts_at,status,booking_source,customers(name,card_token),shops(name)")
    .eq("id", body.appointment_id).eq("shop_id", body.shop_id).maybeSingle();
  if (appointmentError || !appointment) return json({ error: "Appointment not found" }, 404);

  const { data: members, error: memberError } = await sb.from("shop_members").select("user_id").eq("shop_id", body.shop_id);
  if (memberError) return json({ error: memberError.message }, 500);
  const ids = [...new Set((members ?? []).map((m: { user_id: string }) => m.user_id))];
  const { data: subscriptions, error: subError } = ids.length
    ? await sb.from("push_subscriptions").select("id,user_id,endpoint,subscription")
        .eq("shop_id", body.shop_id).in("user_id", ids)
    : { data: [], error: null };
  if (subError) return json({ error: subError.message }, 500);

  const customer = Array.isArray(appointment.customers) ? appointment.customers[0] : appointment.customers;
  const shop = Array.isArray(appointment.shops) ? appointment.shops[0] : appointment.shops;
  const when = new Date(appointment.starts_at).toLocaleString("fa-IR", { dateStyle: "medium", timeStyle: "short" });
  const { data: templateRows, error: templateError } = await sb
    .from("notification_templates").select("template_key,title,body");
  if (templateError) console.warn("Notification templates unavailable; using built-in defaults", templateError);
  const templateMap = new Map((templateRows ?? []).map((row: { template_key: string; title: string; body: string }) => [row.template_key, row]));
  const variables: Record<string, string> = {
    customer_name: customer?.name ?? "مشتری",
    service_name: appointment.service_name ?? "خدمت",
    date_time: when,
    shop_name: shop?.name ?? "",
  };
  const makeMessage = (key: string, fallback: { title: string; body: string }) => {
    const saved = templateMap.get(key) as { title: string; body: string } | undefined;
    const source = saved ?? fallback;
    const fill = (value: string) => {
      let output = String(value);
      for (const [key, replacement] of Object.entries(variables)) {
        output = output.replaceAll(`{{${key}}}`, replacement).replaceAll(`{{ ${key} }}`, replacement).replaceAll(`{${key}}`, replacement).replace(new RegExp(`\\b${key}\\b`, "g"), replacement);
      }
      return output;
    };
    return { title: fill(source.title), body: fill(source.body) };
  };
  const messages: Record<string, { title: string; body: string }> = {
    new_request: makeMessage("barber_new_request", { title: "درخواست نوبت جدید", body: "{{customer_name}} برای {{service_name}} درخواست نوبت داده است." }),
    confirmed: makeMessage("barber_confirmed", { title: "نوبت ثبت شد", body: "نوبت {{customer_name}} برای {{date_time}} تأیید شد." }),
    reminder: makeMessage("barber_reminder", { title: "یادآوری نوبت", body: "نوبت {{customer_name}} برای {{date_time}} نزدیک است." }),
  };
  webpush.setVapidDetails(subject, publicKey, privateKey);
  let sent = 0, removed = 0;
  for (const sub of subscriptions ?? []) {
    try {
      await webpush.sendNotification(sub.subscription, JSON.stringify({
        title: messages[body.event_type].title,
        body: `${shop?.name ? shop.name + " · " : ""}${messages[body.event_type].body}`,
        tag: `cutcard-${body.event_type}-${appointment.id}`,
        url: "./cloud.html",
      }));
      sent++;
    } catch (error) {
      const status = (error as { statusCode?: number }).statusCode;
      if (status === 404 || status === 410) {
        await sb.from("push_subscriptions").delete().eq("id", sub.id);
        removed++;
      } else console.error("Web push send failed", error);
    }
  }

  // QR-card customer receives confirmation and scheduled reminder pushes.
  if (body.event_type === "confirmed" || body.event_type === "reminder") {
    const { data: customerSubs, error: customerSubError } = await sb
      .from("customer_push_subscriptions")
      .select("id,endpoint,subscription")
      .eq("shop_id", body.shop_id)
      .eq("customer_id", appointment.customer_id);
    if (customerSubError) return json({ error: customerSubError.message }, 500);
    const barberBooked = appointment.booking_source === "barber";
    const customerMessage = body.event_type === "confirmed"
      ? barberBooked
        ? makeMessage("customer_confirmed_barber", { title: "یه وقت مخصوص برات ثبت شد ✂️💈", body: `آرایشگرت ساعت ${when} رو برات خالی کرده؛ یادت نره خودت رو سر وقت برسونی ✂️💈` })
        : makeMessage("customer_confirmed_online", { title: "نوبتت تأیید شد ✂️", body: "درخواستت تأیید شد! آرایشگرت منتظرته دیر نکنی😉" })
      : makeMessage("customer_reminder", { title: "یادآوری نوبت ✂️", body: "حواست باشه! ✂️ فقط ۱۵ دقیقه تا نوبتت مونده، آرایشگرت منتظرته 😎" });
    for (const sub of customerSubs ?? []) {
      try {
        await webpush.sendNotification(sub.subscription, JSON.stringify({
          title: customerMessage.title,
          body: customerMessage.body,
          tag: `cutcard-customer-${body.event_type}-${appointment.id}`,
          url: "./cloud.html?card=" + encodeURIComponent(customer?.card_token ?? ""),
        }));
        sent++;
      } catch (error) {
        const status = (error as { statusCode?: number }).statusCode;
        if (status === 404 || status === 410) {
          await sb.from("customer_push_subscriptions").delete().eq("id", sub.id);
          removed++;
        } else console.error("Customer web push send failed", error);
      }
    }
  }
  return json({ sent, removed });
});
