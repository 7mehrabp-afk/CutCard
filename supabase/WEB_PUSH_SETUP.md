# راه‌اندازی اعلان پس‌زمینه CUTCARD

این قابلیت با Web Push کار می‌کند. فایل‌های پروژه آماده شده‌اند، اما تا اجرای مراحل زیر از داخل Supabase اعلان در حالت بسته بودن برنامه ارسال نمی‌شود.

## 1) ساخت کلیدهای VAPID
روی کامپیوتر با Node.js اجرا کن:
```bash
npx web-push generate-vapid-keys
```
خروجی شامل Public Key و Private Key است. Private Key را هرگز در سایت، GitHub یا چت قرار نده.

## 2) تنظیم Secrets تابع
از Supabase Dashboard > Edge Functions > Secrets این مقادیر را اضافه کن:
- `VAPID_PUBLIC_KEY` = کلید عمومی
- `VAPID_PRIVATE_KEY` = کلید خصوصی
- `VAPID_SUBJECT` = یک ایمیل تماس معتبر با قالب `mailto:...`
- `CUT_CARD_PUSH_SECRET` = یک رمز تصادفی بلند که خودت می‌سازی

## 3) انتشار تابع
از ریشه مخزن:
```bash
supabase functions deploy appointment-push
```
تابع از `SUPABASE_URL` و `SUPABASE_SERVICE_ROLE_KEY` داخلی محیط Supabase استفاده می‌کند؛ این کلید را در اختیار کسی قرار نده.

## 4) افزودن دو Secret به Vault دیتابیس
در SQL Editor، آدرس کامل تابع و همان رمز مرحله 2 را وارد کن:
```sql
select vault.create_secret(
 'https://pmyxvzpbcckdiryqdmfy.supabase.co/functions/v1/appointment-push',
 'cutcard_push_function_url'
);
select vault.create_secret('رمز-مرحله-۲', 'cutcard_push_secret');
```
اگر Vault در پروژه فعال نیست، از Database > Extensions آن را فعال کن. اگر secret با همین نام از قبل وجود دارد، مقدار آن را از بخش Vault مدیریت کن؛ دوباره‌سازی نام تکراری انجام نده.

## 5) اجرای SQL
حالا در Supabase Dashboard > SQL Editor، کل محتوای فایل `supabase/web_push_migration.sql` را اجرا کن. این مهاجرت فقط جدول‌های جدید و trigger/زمان‌بندی اعلان را اضافه می‌کند و اطلاعات مشتری‌ها، کارت‌ها و نوبت‌های قبلی را پاک نمی‌کند.

اگر خطا مربوط به نبودن extensionهای `pg_net` یا `pg_cron` بود، از Database > Extensions آن‌ها را فعال کن و SQL را دوباره اجرا کن.

## 6) تست
بعد از موفقیت مراحل بالا، سایت را با Chrome اندروید باز کن، وارد حساب آرایشگر شو، آرایشگاهت را باز کن و «فعال‌سازی اعلان‌ها» را بزن. اجازه اعلان را تأیید کن. بعد صفحه را ببند و یک درخواست نوبت آزمایشی از QR مشتری ثبت کن. اعلان درخواست باید حتی با بسته بودن سایت برسد. یادآوری نوبت‌های تأییدشده نیز حدود ۱۰ دقیقه قبل از شروع، با زمان‌بندی سرور ارسال می‌شود.

اگر گوشی اعلان‌های Chrome را محدود کرده باشد یا Battery Saver اجرای پس‌زمینه را ببندد، باید تنظیمات اعلان و باتری Chrome را هم بررسی کنی.
