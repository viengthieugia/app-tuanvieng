# Quy tắc làm việc mặc định cho dự án Sổ Lương

Các quy tắc dưới đây áp dụng mặc định cho mọi lượt chỉnh sửa và kiểm thử cục bộ trong workspace này (trừ khi người dùng có chỉ định khác):

1. **Môi trường xem thử cục bộ mặc định**:
   - Luôn chạy và mở xem thử trên máy tại host mặc định: `http://localhost:8081/` (cổng `8081`).
   - Ví dụ lệnh chạy server tĩnh cục bộ: `py -m http.server 8081 --bind 127.0.0.1` (hoặc `127.0.0.1:8081`).

2. **Ràng buộc triển khai & Git**:
   - Tuyệt đối **KHÔNG** push lên GitHub.
   - Tuyệt đối **KHÔNG** deploy/up lên Netlify hay bất kỳ môi trường production nào.

3. **Đăng nhập / OAuth & Origin**:
   - Khi làm các tính năng liên quan đến đăng nhập / OAuth, luôn giữ hỗ trợ động cho `http://localhost:8081/` (theo `window.location.origin`), không ép/hardcode redirect về `https://soluong.netlify.app/` khi chạy local.
