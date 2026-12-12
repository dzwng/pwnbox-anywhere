# Pwnbox Anywhere

Bật, tắt và đổi hệ điều hành các PC ở nhà từ bất cứ đâu, qua Tailscale.
Một chiếc ThinkPad chạy Debian 24/7 làm "người gác cổng": nó gửi Wake-on-LAN,
ra lệnh tắt máy và đổi OS, rồi tự kiểm tra kết quả. Các PC chỉ bật khi bạn cần.

```mermaid
flowchart LR
    you["MacBook / điện thoại"] -- "Tailscale: dashboard HTTPS" --> tp["ThinkPad Debian<br/>bật 24/7"]
    tp -- "Wake-on-LAN + SSH (LAN)" --> main["PC chính<br/>Windows 11 ⇄ Ubuntu"]
    tp -- "Wake-on-LAN + SSH (LAN)" --> kali["PC Kali<br/>bare metal"]
    you -. "SSH / RustDesk thẳng tới PC qua Tailscale" .-> main
    you -.-> kali
```

Repo này chỉ lo phần **nguồn điện và hệ điều hành**. Khi PC đã lên, bạn làm việc
trực tiếp với nó bằng SSH hoặc RustDesk qua Tailscale, không đi vòng qua ThinkPad.

## Dùng thế nào

Mở dashboard (trang web chạy ngay trên ThinkPad) từ điện thoại hoặc laptop trong
tailnet của bạn. Mỗi PC có một công tắc: bấm trạng thái muốn tới, xác nhận, rồi xem tiến trình.

| Máy | Nút | Kết quả |
|---|---|---|
| PC chính | **Windows** | Bật vào Windows, hoặc restart từ Ubuntu sang Windows |
| PC chính | **Ubuntu** | Bật vào Ubuntu, hoặc restart từ Windows sang Ubuntu |
| PC chính | **Off** | Tắt máy |
| PC Kali | **On** / **Off** | Bật / tắt máy |
| Cả hai | **Restart** | Khởi động lại và quay về đúng hệ điều hành đang chạy |

Nút **Restart** chỉ hiện khi PC đang chạy. Trên PC chính đang ở Ubuntu, restart đi vòng
qua Windows (hệ điều hành mặc định khi khởi động) rồi mới về Ubuntu, nên mất vài phút.

Ngoài ra dashboard còn có:

- Sơ đồ 3D nhỏ cho thấy máy nào đang bật và đang chạy gì.
- CPU, RAM, ổ đĩa, GPU của PC đang chạy và sức khoẻ ThinkPad.
- Lịch sử thao tác kèm log (**Activity**) và nút kiểm tra kết nối (**Connection check**).

Một thao tác chỉ báo xong khi máy **thật sự** ở trạng thái bạn yêu cầu: controller chờ
đúng hệ điều hành trả lời qua SSH, hoặc chờ máy im lặng hẳn khi tắt. Hai PC độc lập
với nhau, có thể thao tác cùng lúc.

> Đổi OS, restart và tắt máy sẽ đóng mọi thứ đang mở trên PC đó. Lưu công việc trước.

Trên iPhone, mở dashboard bằng Safari rồi chọn *Chia sẻ → Thêm vào Màn hình chính*:
nó chạy toàn màn hình với icon riêng như một app.

Xem thử trên máy bạn, không cần phần cứng nào (mật khẩu `pwnbox-demo`):

```bash
python web/app.py --demo
# mở http://127.0.0.1:8787
```

Dashboard gọi một lệnh nhỏ trên ThinkPad. Khi cần, bạn cũng có thể gõ thẳng lệnh đó
(sau khi SSH vào ThinkPad):

```bash
pwnbox status                      # hai PC đang làm gì
pwnbox main windows|ubuntu|restart|off
pwnbox kali on|restart|off
pwnbox doctor                      # kiểm tra config, LAN và SSH
```

## Cách hoạt động

- **Bật máy**: ThinkPad gửi magic packet Wake-on-LAN tới card mạng có dây của PC.
- **PC chính luôn khởi động vào Windows.** Muốn sang Ubuntu, Windows tự đặt
  "lần khởi động kế tiếp là Ubuntu" rồi restart. Chiều ngược lại Ubuntu làm tương tự.
  Thứ tự boot cố định trong BIOS không bao giờ bị sửa.
- **Restart**: hệ điều hành đang chạy tự reboot; controller chỉ tin là đã restart khi
  thấy nó ngừng trả lời rồi trả lời lại.
- **Tắt máy**: hệ điều hành đang chạy tự shutdown sạch; controller chờ đến khi máy
  không còn trả lời ping trong lúc router vẫn trả lời.
- **Trạng thái** của mỗi PC là một trong: `WINDOWS`, `UBUNTU`, `KALI` (đã xác minh
  qua SSH), `OFF`, `TRANSITIONING` (đang khởi động hoặc tắt), `UNKNOWN` (có tín hiệu
  nhưng không xác minh được, khi đó controller không gửi lệnh tắt hay đổi OS).

## Cài đặt

Toàn bộ từ A đến Z, theo từng máy: **[docs/setup.md](docs/setup.md)**.

Đang dùng bản cũ (một PC, Kali dual boot hoặc VMware)? Xem mục
[Nâng cấp từ bản một PC](docs/setup.md#12-nâng-cấp-từ-bản-một-pc).

## Trong repo có gì

| Đường dẫn | Nội dung |
|---|---|
| `bin/pwnbox`, `lib/` | Controller (bash) chạy trên ThinkPad |
| `web/` | Dashboard: Python thuần, không cần cài thêm thư viện; giao diện trong `web/static/` |
| `setup/setup-thinkpad.sh` | Cài và cập nhật controller + dashboard trên ThinkPad |
| `setup/setup-windows.ps1` | Cho phép ThinkPad điều khiển Windows của PC chính |
| `setup/setup-linux.sh` | Cho phép ThinkPad điều khiển Ubuntu và Kali |
| `setup/deploy-from-windows.ps1` | Đẩy bản mới từ Windows sang ThinkPad |
| `config/pwnbox.conf.example` | File config mẫu của controller |
| `tests/` | Test với máy giả lập, không đụng tới phần cứng thật |

## An toàn

- Dashboard chỉ nghe trên loopback của ThinkPad và ra ngoài qua Tailscale Serve
  (HTTPS, chỉ thiết bị trong tailnet). Đăng nhập bằng mật khẩu, mọi thao tác cần
  xác nhận và có chống CSRF.
- ThinkPad dùng một SSH key riêng cho từng hệ điều hành. Trên Ubuntu và Kali, key đó
  bị khoá vào đúng một chương trình chỉ biết: báo trạng thái, đọc số liệu, restart,
  tắt máy và (trên PC chính) restart sang Windows. Không mở được shell.
- Host key của từng máy được ghim; controller không dùng SSH config hay agent của bạn.
- Một lệnh nguồn không bao giờ được gửi hai lần. Mất kết nối giữa chừng thì controller
  quan sát máy để biết kết quả, không gửi lại.

## Chạy test

```bash
bash tests/test-orchestration.sh      # controller với hai PC giả lập (cần Linux hoặc WSL)
bash tests/test-linux-control.sh      # chương trình bị khoá trên Ubuntu/Kali
bash tests/test-metrics-endpoints.sh
python3 tests/test-wol.py
python3 -m unittest discover -s tests -p "test_*.py"
```

Trên Windows có thêm `tests/test-windows-metrics.ps1`.

## Giấy phép

[MIT](LICENSE). Dashboard kèm [three.js](https://threejs.org) (MIT) trong `web/static/vendor/`.
