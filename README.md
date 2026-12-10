# retard block list auto sync steam

Tampermonkey userscript đồng bộ block list giữa nhiều acc Steam. Block hoặc unblock ai ở acc này, Sync ở acc kia thì acc kia cũng block hoặc unblock theo.

## Cài đặt
1. Cài extension [Tampermonkey](https://www.tampermonkey.net/).
2. Mở file [`steam-block-sync.user.js`](steam-block-sync.user.js) → bấm **Raw** → Tampermonkey hỏi cài thì bấm **Install**.

## Cách dùng
1. Acc 1: steamcommunity.com → Profile → Friends → **Blocked** → bấm **Sync**.
2. Đổi sang acc 2 trên cùng trình duyệt → trang **Blocked** → **Sync**.
3. Sau này mỗi lần block thêm ai thì Sync lại ở cả 2 acc.

Nếu 2 acc dùng 2 trình duyệt hoặc 2 máy khác nhau: **Export** ở bên này, **Import** ở bên kia, rồi **Sync**.

## Lưu ý
- Script chỉ thấy người bị block trên Steam (profile → More → Block all communication). Mute trên scoreboard CS2 không tính.
- Trước khi block hoặc unblock, script luôn hỏi xác nhận.
