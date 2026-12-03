# K-Erase AI — bản chuyển Firebase sang Supabase

Gói này gồm hai trang HTML đã chuyển sang Supabase Auth + PostgreSQL + Realtime, SQL khởi tạo database và hai Supabase Edge Functions. Giao diện chính được giữ lại; các mật khẩu dạng văn bản thuần và đăng nhập admin mặc định đã bị loại bỏ.

## 1. Cấu hình hai trang HTML

Mở `index.html` và `admin.html`. Trong phần đầu của `<script type="module">`, thay hai dòng sau bằng cùng thông tin của Supabase Project:

```js
const SUPABASE_URL = "https://YOUR_PROJECT_REF.supabase.co";
const SUPABASE_PUBLISHABLE_KEY = "YOUR_SUPABASE_PUBLISHABLE_KEY";
```

Lấy thông tin tại Supabase Dashboard → Project Settings → API. Dùng **Project URL** và **Publishable key** (`sb_publishable_...`) hoặc legacy anon public key.

Chỉ được dùng public/publishable key ở frontend. Không được đặt `sb_secret`, `service_role`, Database password hoặc Gemini API key trong HTML hay repository GitHub.

## 2. Khởi tạo database

1. Vào Supabase Dashboard → SQL Editor → New query.
2. Mở `supabase-schema.sql`, sao chép toàn bộ nội dung và dán vào SQL Editor.
3. Nhấn Run, rồi kiểm tra Table Editor có các bảng `profiles`, `app_settings`, `transactions`, `usage_logs`, `audit_logs`.

SQL bật RLS, cấu hình quyền đọc/ghi theo người dùng và admin, tạo profile khi đăng ký Auth, tạo RPC xử lý số dư, tạo yêu cầu nạp, duyệt/từ chối nạp và hoàn Sấm Sét nếu Gemini lỗi. Khách hàng phải tạo đơn bằng RPC `create_topup_request`; không cho phép tự ghi số Sấm Sét trong giao dịch.

Nếu bạn đã chạy file SQL phiên bản trước, hãy chạy **toàn bộ file SQL mới này một lần nữa** để cập nhật hàm hoàn lượt và chính sách giao dịch. Script dùng `create or replace` và drop/recreate các policy liên quan.

## 3. Cấu hình Supabase Auth

Trong Dashboard → Authentication → Sign In / Providers → Email:

- Bật Email provider.
- Tắt **Confirm email** cho luồng đăng nhập bằng username của giao diện hiện tại.

Mã chuyển username thành email định danh nội bộ dạng `username@k-erase-ai.invalid`. Email này không nhận được thư khôi phục mật khẩu; người dùng quên mật khẩu cần liên hệ admin. Mật khẩu mới tối thiểu 6 ký tự.

## 4. Tạo admin đầu tiên

1. Sau khi cấu hình URL/key và triển khai database, mở trang khách `index.html`.
2. Đăng ký một tài khoản với username bạn muốn dùng làm admin.
3. Trong Supabase → SQL Editor, chạy câu lệnh sau và thay username:

```sql
update public.profiles
set role = 'admin'
where username = 'YOUR_ADMIN_USERNAME';
```

4. Mở `admin.html`, đăng nhập bằng username và mật khẩu đó.

Không còn tài khoản mặc định `admin/admin123`. Admin không thể xem hoặc xuất mật khẩu người dùng; chỉ có thể đặt lại mật khẩu qua Edge Function.

## 5. Triển khai Edge Functions

Gói đã có `supabase/config.toml` và hai hàm:

- `admin-users`: tạo tài khoản, đặt lại mật khẩu, xóa tài khoản; chỉ admin được gọi. Service role chỉ được dùng ở phía server.
- `gemini-inpaint`: xác thực người dùng, trừ một Sấm Sét nguyên tử trước khi gọi Gemini, hoàn lượt nếu Gemini lỗi và giữ lại lượt nếu Gemini trả ảnh thành công.

Cài Supabase CLI, mở terminal tại thư mục gói này, rồi chạy:

```bash
supabase login
supabase link --project-ref YOUR_PROJECT_REF
supabase functions deploy admin-users
supabase functions deploy gemini-inpaint
supabase secrets set GEMINI_API_KEY=YOUR_GEMINI_API_KEY
```

Thay `YOUR_PROJECT_REF` bằng Project Reference của Supabase (phần đứng trước `.supabase.co`). Gemini key chỉ đặt dưới dạng Supabase Secret; không đưa vào HTML hoặc Git.

## 6. Đưa lên GitHub Pages

Trong repository GitHub Pages hiện tại, thay file:

- `index.html` bằng `index.html` trong gói này.
- `admin.html` bằng `admin.html` trong gói này.

Nếu muốn triển khai Edge Functions bằng CLI, đưa cả thư mục `supabase/` trong gói vào thư mục gốc repository hoặc một thư mục dự án riêng để chạy CLI.

Sau đó commit/push. Trang khách có URL dạng `/Erase-ai/`, trang quản trị `/Erase-ai/admin.html` theo tên repository hiện tại.

## 7. Chức năng và giới hạn cần biết

- Dữ liệu và tài khoản Firebase cũ **không tự động được chuyển** sang Supabase. Người dùng sẽ cần đăng ký lại hoặc thực hiện một đợt migrate riêng.
- “Tôi đã chuyển khoản” chỉ xác nhận người dùng gửi thông tin; tiền không được tự động cộng. Admin phải kiểm tra tiền vào thực tế và duyệt giao dịch trong trang quản trị.
- Gemini xử lý qua Edge Function. Nếu function chưa deploy hoặc chưa có `GEMINI_API_KEY`, trang có thể dùng nhánh xử lý offline cũ; nhánh offline sẽ trừ lượt qua RPC database.
- Đã kiểm tra cú pháp JavaScript của hai module HTML bằng Node. Chưa thể kiểm thử với project Supabase thật hoặc xác nhận deploy, vì gói không chứa Project URL/key và quyền truy cập vào project của bạn.
- Trước khi mở cho người dùng thật, hãy thử đăng ký, đăng nhập, dùng lượt AI, tạo yêu cầu nạp, duyệt/từ chối giao dịch và kiểm tra quyền của tài khoản thường/admin.
