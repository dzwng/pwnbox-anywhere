# Cài đặt Pwnbox Anywhere từ A đến Z

Làm lần lượt từ trên xuống. Mỗi mục ghi rõ **chạy trên máy nào**.
Mọi IP dạng `192.0.2.x`, MAC, tên user và GUID trong tài liệu là ví dụ: thay bằng
giá trị của bạn.

| Bước | Máy | Việc |
|---|---|---|
| [1](#1-chuẩn-bị) | tất cả | Mạng dây, Tailscale, IP cố định, BIOS |
| [2](#2-thinkpad-cài-controller-và-tạo-key) | ThinkPad | Cài controller, tạo SSH key |
| [3](#3-pc-chính-windows) | PC chính | Windows: SSH, Wake-on-LAN, lấy GUID của Ubuntu |
| [4](#4-pc-chính-ubuntu) | PC chính | Ubuntu: cài chương trình điều khiển |
| [5](#5-pc-kali) | PC Kali | Cài chương trình điều khiển, bật Wake-on-LAN |
| [6](#6-thinkpad-điền-config) | ThinkPad | Điền `pwnbox.conf` |
| [7](#7-thinkpad-xác-minh-host-key) | ThinkPad | Kết nối lần đầu tới từng hệ điều hành |
| [8](#8-chạy-thử) | ThinkPad | Thử từng thao tác |
| [9](#9-dashboard) | ThinkPad | Dashboard qua Tailscale |
| [10](#10-dùng-hằng-ngày) | điện thoại, laptop | Dùng hằng ngày |

Phần tham khảo: [thứ tự boot](#11-thứ-tự-boot-của-pc-chính),
[nâng cấp từ bản một PC](#12-nâng-cấp-từ-bản-một-pc), [cập nhật](#13-cập-nhật),
[xử lý sự cố](#14-xử-lý-sự-cố).

## 1. Chuẩn bị

**Mạng**

- ThinkPad, PC chính và PC Kali cắm **dây Ethernet** vào cùng một router/switch.
  Wake-on-LAN không đi qua Wi-Fi và không đi qua Tailscale.
- Trong router, đặt **DHCP cố định** (static lease) cho card mạng dây của PC chính và
  của PC Kali. Windows và Ubuntu trên PC chính dùng chung một card nên chung một IP.
- Ghi lại IP của router (ví dụ `192.0.2.1`): controller ping nó để biết LAN còn sống.

**Tailscale**

- Cài Tailscale và đăng nhập cùng một tài khoản trên ThinkPad, Windows, Ubuntu, Kali
  và các thiết bị bạn dùng để điều khiển.
- Trong admin console, bật **MagicDNS** và **HTTPS Certificates** (dashboard cần).

**BIOS của hai PC**

- Bật Wake-on-LAN. Tên tuỳ hãng: *Wake on LAN*, *Power On By PCI-E*, *Resume by PCI-E device*.
- Tắt *ErP Ready* / *Deep Sleep* nếu có, vì chúng cắt điện card mạng khi máy tắt.
- PC chính: để **Windows Boot Manager đứng đầu** thứ tự boot
  ([vì sao](#11-thứ-tự-boot-của-pc-chính)).

**ThinkPad không được ngủ khi gập máy**

```bash
sudo mkdir -p /etc/systemd/logind.conf.d
printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' |
  sudo tee /etc/systemd/logind.conf.d/pwnbox.conf
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
sudo reboot
```

## 2. ThinkPad: cài controller và tạo key

Đăng nhập bằng user thường (không phải root):

```bash
sudo apt-get install -y git
git clone https://github.com/dzwng/pwnbox-anywhere.git
cd pwnbox-anywhere
bash setup/setup-thinkpad.sh
```

Script cài lệnh `pwnbox`, tạo `~/.config/pwnbox/pwnbox.conf` từ file mẫu, rồi dựng
dashboard: nó in ra địa chỉ dashboard và hỏi bạn đặt mật khẩu (ít nhất 12 ký tự).
Chạy lại script bất cứ lúc nào cũng an toàn; config, key và mật khẩu được giữ nguyên.

Tạo ba key, mỗi hệ điều hành một key, **không đặt passphrase** (controller chạy tự động):

```bash
for os in windows ubuntu kali; do
  ssh-keygen -t ed25519 -N '' -f ~/.ssh/pwnbox_control_$os -C "pwnbox-control-$os"
done
touch ~/.ssh/pwnbox_control_known_hosts && chmod 600 ~/.ssh/pwnbox_control_known_hosts
```

Private key ở yên trên ThinkPad. Các bước sau chỉ cần **một dòng** `ssh-ed25519 ...` trong
file `.pub` tương ứng (ví dụ `cat ~/.ssh/pwnbox_control_kali.pub`): copy dòng đó để dán
vào lệnh cài trên máy đích.

## 3. PC chính: Windows

Đăng nhập bằng tài khoản administrator mà ThinkPad sẽ dùng. Lưu public key Windows
thành file, ví dụ `pwnbox_control_windows.pub`, rồi mở **PowerShell (Run as administrator)**
trong thư mục repo:

```powershell
Get-NetAdapter -Physical        # tìm tên card mạng dây, thường là "Ethernet"
Set-ExecutionPolicy -Scope Process Bypass
.\setup\setup-windows.ps1 -PublicKeyFile .\pwnbox_control_windows.pub -EnableWakeOnLan -EthernetAdapter Ethernet -DisableFastStartup
```

Script cài OpenSSH Server, mở cổng 22 cho LAN và Tailscale, cài key, bật Wake-on-LAN
trên card mạng và tắt Fast Startup (Fast Startup làm Windows "tắt giả", Wake-on-LAN và
việc đổi OS sẽ không ổn định). Nó không đụng tới BIOS hay phân vùng.
Cài xong thì file `.pub` không còn cần nữa, xoá được.

Cuối cùng script in ra thông tin máy. Ghi lại ba thứ:

1. **MAC** của card mạng dây (dạng `AA-BB-CC-DD-EE-01`, khi điền config đổi `-` thành `:`).
2. **GUID của Ubuntu** trong phần `Firmware`: mục có `description` là `ubuntu`,
   lấy dòng `identifier`, ví dụ `{01234567-89ab-cdef-0123-456789abcdef}`.
3. **Fingerprint host key** của Windows, để so ở bước 7:

```powershell
ssh-keygen -lf "$env:ProgramData\ssh\ssh_host_ed25519_key.pub"
```

## 4. PC chính: Ubuntu

Khởi động vào Ubuntu, rồi chạy (dán dòng public key Ubuntu vào giữa hai dấu nháy đơn):

```bash
sudo efibootmgr | grep -i windows      # ví dụ: Boot0000* Windows Boot Manager  ->  ID là 0000
git clone https://github.com/dzwng/pwnbox-anywhere.git /tmp/pwnbox-anywhere
sudo bash /tmp/pwnbox-anywhere/setup/setup-linux.sh --public-key 'ssh-ed25519 AAAA...' --windows-boot-id 0000
rm -rf /tmp/pwnbox-anywhere
```

Repo chỉ cần lúc cài, nên clone vào `/tmp` và xoá ngay sau đó.

Script cài một chương trình nhỏ tại `/usr/local/libexec/pwnbox-linux-control` và khoá
key của ThinkPad vào đúng chương trình đó. Key này chỉ làm được: báo trạng thái,
đọc số liệu, restart, tắt máy, restart sang Windows. Script không sửa GRUB hay thứ tự boot.

Script in ra **fingerprint host key** (ghi lại cho bước 7) và trạng thái Wake-on-LAN
của card mạng. Nếu dòng `Wake-on` không phải `g`, làm theo
[Bật Wake-on-LAN trên Linux](#bật-wake-on-lan-trên-linux).

## 5. PC Kali

Giống Ubuntu nhưng **không** có `--windows-boot-id`, vì máy này chỉ có một hệ điều hành:

```bash
git clone https://github.com/dzwng/pwnbox-anywhere.git /tmp/pwnbox-anywhere
sudo bash /tmp/pwnbox-anywhere/setup/setup-linux.sh --public-key 'ssh-ed25519 AAAA...'
rm -rf /tmp/pwnbox-anywhere
```

Ghi lại ba thứ script in ra ở cuối: **fingerprint host key**, **MAC** của card mạng dây
và dòng `Wake-on`.

### Bật Wake-on-LAN trên Linux

Áp dụng cho Ubuntu và Kali (cả hai dùng NetworkManager):

```bash
nmcli -t -f NAME,DEVICE connection show --active          # tên kết nối dây, ví dụ "Wired connection 1"
sudo nmcli connection modify "Wired connection 1" 802-3-ethernet.wake-on-lan magic
sudo nmcli connection up "Wired connection 1"
sudo ethtool eth0 | grep Wake-on                          # phải là: Wake-on: g
```

Thay `eth0` bằng tên card của bạn (`ip -br link`). Nếu `Supports Wake-on` không có chữ `g`,
card hoặc BIOS chưa bật Wake-on-LAN: xem lại bước 1.

## 6. ThinkPad: điền config

```bash
nano ~/.config/pwnbox/pwnbox.conf
```

Chỉ viết `KEY=value`, không dấu nháy, không khoảng trắng quanh dấu `=`:

```ini
# PC chính
MAIN_MAC=AA:BB:CC:DD:EE:01
WINDOWS_HOST=192.0.2.20
WINDOWS_USER=your_windows_user
UBUNTU_HOST=192.0.2.20
UBUNTU_USER=your_ubuntu_user
UBUNTU_BCD_GUID={01234567-89ab-cdef-0123-456789abcdef}

# PC Kali
KALI_MAC=AA:BB:CC:DD:EE:02
KALI_HOST=192.0.2.30
KALI_USER=your_kali_user

# Router
LAN_HEALTH_HOST=192.0.2.1
WOL_BROADCAST=auto
```

- `*_HOST` nên là **IP LAN** đã đặt cố định ở bước 1. Như vậy việc bật/tắt máy không
  phụ thuộc Tailscale trên PC đó.
- `*_MAC` là MAC của card mạng **dây**.
- Các giá trị tuỳ chọn (cổng SSH, thời gian chờ...) có trong
  [`config/pwnbox.conf.example`](../config/pwnbox.conf.example).

## 7. ThinkPad: xác minh host key

Controller chỉ nói chuyện với máy có host key đã được bạn chấp nhận. Với **từng**
hệ điều hành, khi nó đang chạy, kết nối một lần từ ThinkPad. SSH hiện fingerprint:
so với fingerprint đã ghi ở bước 3, 4, 5, đúng thì gõ `yes`.

```bash
check() {  # check OS USER HOST COMMAND
  ssh -F /dev/null -o IdentitiesOnly=yes -i ~/.ssh/pwnbox_control_$1 \
      -o UserKnownHostsFile=~/.ssh/pwnbox_control_known_hosts \
      -o HostKeyAlias=pwnbox-control-$1 "$2@$3" "$4"
}
check kali    your_kali_user    192.0.2.30 status      # in ra: PWNBOX_KALI
check windows your_windows_user 192.0.2.20 "echo ok"   # in ra: ok
check ubuntu  your_ubuntu_user  192.0.2.20 status      # in ra: PWNBOX_UBUNTU (sau khi restart PC chính sang Ubuntu)
```

Windows và Ubuntu chung IP nhưng khác host key; `HostKeyAlias` giúp SSH nhớ riêng từng cái.

## 8. Chạy thử

```bash
pwnbox doctor      # config, router, và từng hệ điều hành
pwnbox status
```

`doctor` phải báo hệ điều hành đang chạy là `verified over SSH`. Sau đó mở dashboard
([mục 9](#9-dashboard)) và thử lần lượt, ngồi cạnh máy trong lần đầu:

| Đang ở | Bấm trên dashboard | Kết quả mong đợi |
|---|---|---|
| Kali tắt | Kali PC → **On** | Máy bật, hiện *Running Kali Linux* |
| Kali bật | Kali PC → **Off** | Máy tắt, hiện *Off* |
| PC chính tắt | Main PC → **Windows** | Bật vào Windows |
| Windows | Main PC → **Ubuntu** | Restart một lần sang Ubuntu |
| Ubuntu | Main PC → **Windows** | Restart một lần sang Windows |
| PC chính tắt | Main PC → **Ubuntu** | Bật vào Windows, rồi tự restart sang Ubuntu |
| Ubuntu hoặc Windows | Main PC → **Off** | Máy tắt |
| Kali bật | Kali PC → **Restart** | Máy khởi động lại, hiện lại *Running Kali Linux* |
| Windows | Main PC → **Restart** | Khởi động lại vào Windows |
| Ubuntu | Main PC → **Restart** | Restart sang Windows, rồi tự restart về Ubuntu |
| Sau khi tắt từ Ubuntu | Main PC → **Windows** | Vẫn bật lại được (Wake-on-LAN còn sau khi Linux tắt máy) |

Mỗi nút tương ứng một lệnh (`pwnbox main windows|ubuntu|restart|off`, `pwnbox kali on|restart|off`),
nên bạn cũng có thể thử ngay trong terminal của ThinkPad nếu dashboard chưa sẵn sàng.

## 9. Dashboard

Địa chỉ dashboard được in ra ở cuối `setup-thinkpad.sh`, dạng
`https://ten-thinkpad.tailxxxx.ts.net` (hoặc thêm `:8443` nếu cổng 443 đã có trang khác).
Mở từ bất kỳ thiết bị nào trong tailnet, đăng nhập bằng mật khẩu đã đặt.

```bash
systemctl status pwnbox-web              # dịch vụ dashboard
journalctl -u pwnbox-web -n 50           # log
tailscale serve status                   # đường vào qua Tailscale
```

- **Đổi mật khẩu** (mọi thiết bị bị đăng xuất):

  ```bash
  python3 /usr/local/lib/pwnbox/web/app.py --set-password --public-url https://ten-thinkpad.tailxxxx.ts.net
  sudo systemctl restart pwnbox-web
  ```

- **Gõ tắt `http://ten-thinkpad`** (tuỳ chọn, chỉ chuyển hướng sang HTTPS):

  ```bash
  sudo tailscale serve --bg --tcp=80 tcp://127.0.0.1:8788
  ```

## 10. Dùng hằng ngày

Mở địa chỉ dashboard trên điện thoại hoặc laptop (đang bật Tailscale) và lưu lại.
Mọi việc bật, tắt, restart, đổi OS đều làm ở đây.

- **iPhone**: mở bằng Safari, bấm *Chia sẻ → Thêm vào Màn hình chính*. Dashboard chạy
  toàn màn hình với icon riêng như một app. App này giữ phiên đăng nhập riêng, nên
  lần đầu mở từ icon bạn đăng nhập lại một lần.
- **Máy tính**: bookmark.

Khi PC đã bật, kết nối thẳng tới nó qua Tailscale bằng SSH hoặc RustDesk như bình thường;
repo này không quản lý phần đó.

## 11. Thứ tự boot của PC chính

Wake-on-LAN chỉ bật máy, không chọn được hệ điều hành: máy vào mục **đứng đầu** thứ tự
boot trong BIOS. Thiết kế ở đây coi Windows là mặc định, còn Ubuntu được chọn bằng
"khởi động một lần" (BootNext). Nhờ vậy không có gì trong BIOS bị ghi đè thường xuyên.

Một số BIOS, hoặc bản cập nhật GRUB của Ubuntu, tự đẩy `ubuntu` lên đầu. Khi đó
nút **Windows** vẫn hoạt động (controller thấy Ubuntu lên và restart sang Windows),
chỉ chậm hơn một lần khởi động, và controller in cảnh báo
`Windows is no longer first`. `pwnbox doctor` cũng báo dòng `Boot order`.

Sửa lại, chọn một cách:

- Trong BIOS: kéo *Windows Boot Manager* lên đầu.
- Từ Ubuntu: `sudo efibootmgr` để xem các ID, rồi `sudo efibootmgr -o 0000,0002`
  (Windows trước, Ubuntu sau; dùng ID của máy bạn).
- Từ Windows (PowerShell admin): `bcdedit /set '{fwbootmgr}' displayorder '{bootmgr}' /addfirst`

## 12. Nâng cấp từ bản một PC

Bản cũ điều khiển một PC (Windows + Kali/Ubuntu dual boot, kèm Kali VMware). Bản này
bỏ VMware, bỏ các lệnh `bootnext-*`/`reboot-*`/`wake`/`vm-*`, bỏ các helper VNC/SOCKS
và lệnh `pwnbox` trên Mac, và thêm PC Kali riêng. **Windows và Ubuntu đã cài theo bản cũ không cần cài lại**;
chỉ cần cập nhật ThinkPad, sửa config và cài PC Kali.

1. Cập nhật ThinkPad: xem [mục 13](#13-cập-nhật).
2. Đổi tên các key trong config (bản cũ gọi Ubuntu là `KALI_*`):

   | Bản cũ | Bản này |
   |---|---|
   | `DESKTOP_MAC` | `MAIN_MAC` |
   | `KALI_HOST`, `KALI_USER`, `KALI_SSH_PORT`, `KALI_IDENTITY_FILE` | `UBUNTU_HOST`, `UBUNTU_USER`, `UBUNTU_SSH_PORT`, `UBUNTU_IDENTITY_FILE` |
   | `KALI_WINDOWS_BCD_GUID` | `UBUNTU_BCD_GUID` |
   | `LINUX_OS`, `WINDOWS_BOOT_ID`, `KALI_BOOT_ID`, `OFF_CACHE_TTL` | xoá |

   Làm bằng một lệnh (có giữ bản sao lưu):

   ```bash
   cd ~/.config/pwnbox
   if grep -q '^DESKTOP_MAC=' pwnbox.conf; then
     cp pwnbox.conf pwnbox.conf.bak
     sed -i -E -e 's/^DESKTOP_MAC=/MAIN_MAC=/' -e 's/^KALI_WINDOWS_BCD_GUID=/UBUNTU_BCD_GUID=/' \
       -e 's/^KALI_(HOST|USER|SSH_PORT|IDENTITY_FILE)=/UBUNTU_\1=/' \
       -e '/^(LINUX_OS|WINDOWS_BOOT_ID|KALI_BOOT_ID|OFF_CACHE_TTL)=/d' pwnbox.conf
     echo 'Converted.'
   else
     echo 'Already in the new format; nothing changed.'
   fi
   ```

   Lệnh chỉ chạy khi file còn ở định dạng cũ, nên lỡ chạy lại cũng không làm hỏng các dòng `KALI_*` mới.

   Sau đó kiểm tra file có dòng `LAN_HEALTH_HOST=` trỏ tới IP router (bản cũ cho phép bỏ trống,
   bản này bắt buộc): `grep LAN_HEALTH_HOST pwnbox.conf`.

3. Tạo key cho Kali và xoá host key Kali cũ (nếu trước đây từng dùng Kali dual boot):

   ```bash
   ssh-keygen -t ed25519 -N '' -f ~/.ssh/pwnbox_control_kali -C pwnbox-control-kali   # bỏ qua nếu file đã có
   ssh-keygen -R pwnbox-control-kali -f ~/.ssh/pwnbox_control_known_hosts
   ```

4. Cài PC Kali theo [mục 5](#5-pc-kali), thêm `KALI_MAC`, `KALI_HOST`, `KALI_USER`
   vào config ([mục 6](#6-thinkpad-điền-config)), xác minh host key Kali
   ([mục 7](#7-thinkpad-xác-minh-host-key)), rồi `pwnbox doctor`.

5. Trên Mac, nếu `~/.zshrc` còn dòng `source ~/.config/pwnbox/aliases.zsh` của bản cũ
   thì xoá dòng đó: các hàm `pwnbox`, `pc_up`, `kali_up`, `pwnbox_vnc`... không còn dùng được.

6. Dọn những gì bản cũ để lại (không bắt buộc, mọi thứ vẫn chạy nếu bỏ qua):

   - **ThinkPad**: config, key và danh sách website của các tính năng đã bỏ, và bản sao lưu
     config sau khi `pwnbox doctor` đã ổn.

     ```bash
     rm -f ~/.config/pwnbox/vmware.conf ~/.config/pwnbox/sites.json ~/.config/pwnbox/pwnbox.conf.bak
     rm -f ~/.ssh/pwnbox_control_kali_vm ~/.ssh/pwnbox_control_kali_vm.pub ~/.ssh/pwnbox_vm_known_hosts
     rm -f ~/.local/state/pwnbox/state-* ~/.local/state/pwnbox/operation.lock ~/.local/state/pwnbox/*.err
     ```

   - **Ubuntu trên PC chính**: chạy lại lệnh cài ở [mục 4](#4-pc-chính-ubuntu). Nó thay chương trình
     `pwnbox-kali-control` bằng tên mới và xoá file cũ trong `/etc/pwnbox` và `/etc/sudoers.d`.
   - **Windows trên PC chính** (PowerShell admin), nếu từng cài phần VMware:

     ```powershell
     Unregister-ScheduledTask -TaskName 'Pwnbox Kali VMware' -Confirm:$false
     Remove-Item -Recurse -Force "$env:ProgramData\pwnbox"
     ```

   - **Mac**: xoá `~/.config/pwnbox/` (file `aliases.zsh` cũ) và các mục `Host` không còn dùng
     trong `~/.ssh/config`.

## 13. Cập nhật

Trên ThinkPad, trong thư mục repo:

```bash
git pull && bash setup/setup-thinkpad.sh
```

Hoặc đẩy từ Windows mà không cần repo trên ThinkPad (chỉ gửi những gì đã commit):

```powershell
.\setup\deploy-from-windows.ps1 -Relay your_debian_user@ten-thinkpad
```

Bản cập nhật có thêm lệnh cho máy Linux (ví dụ nút **Restart** của PC Kali) thì chạy lại
lệnh cài ở [mục 5](#5-pc-kali) trên máy đó; chạy lại bao nhiêu lần cũng an toàn. Nếu chưa
làm, dashboard báo `refused the command (exit 2)` và nhắc đúng việc này. Ubuntu trên PC
chính không cần: restart của nó dùng lại lệnh "restart sang Windows" đã có.

## 14. Xử lý sự cố

Bắt đầu bằng `pwnbox doctor` (hoặc **Connection check** trên dashboard).

| Hiện tượng | Nguyên nhân thường gặp | Cách xử lý |
|---|---|---|
| `Wake-on-LAN timed out`, máy không bật | Sai MAC; Wake-on-LAN tắt trong BIOS hoặc hệ điều hành; cắm Wi-Fi thay vì dây | So MAC với `ip -br link` / `Get-NetAdapter`; xem bước 1 và [Wake-on-LAN trên Linux](#bật-wake-on-lan-trên-linux) |
| Bật được sau khi tắt từ Windows nhưng không được sau khi tắt từ Linux (hoặc ngược lại) | Hệ điều hành đó tắt Wake-on-LAN của card khi shutdown | Linux: `Wake-on: g`; Windows: chạy lại `setup-windows.ps1 -EnableWakeOnLan ...` và tắt Fast Startup |
| Máy bật nhưng trạng thái `UNKNOWN` | SSH không xác minh được: sai IP/user, chưa chấp nhận host key, key chưa cài | `pwnbox doctor` in lỗi SSH; làm lại bước 7 |
| `Host key verification failed` | Cài lại hệ điều hành nên host key đổi | `ssh-keygen -R pwnbox-control-<os> -f ~/.ssh/pwnbox_control_known_hosts`, rồi làm lại bước 7 |
| Máy tắt mà trạng thái `UNKNOWN` thay vì `OFF` | Router (`LAN_HEALTH_HOST`) không trả lời ping | Sửa `LAN_HEALTH_HOST` thành IP một thiết bị luôn bật trong LAN |
| Đổi sang Ubuntu báo `refused the command` | Sai `UBUNTU_BCD_GUID`, hoặc BIOS đổi thứ tự boot khi đặt BootNext | Lấy lại GUID bằng `bcdedit /enum firmware`; xem [mục 11](#11-thứ-tự-boot-của-pc-chính) |
| Restart PC Kali báo `refused the command (exit 2)` | Chương trình điều khiển trên Kali cũ hơn controller | Chạy lại lệnh cài ở [mục 5](#5-pc-kali) trên PC Kali |
| `Restart not verified` | Máy nhận lệnh nhưng vẫn trả lời sau thời gian chờ (đang cài update, hoặc một chương trình chặn restart) | Xem trực tiếp trên máy; thử lại sau |
| `old single-PC config format` | Config còn key của bản cũ | [Mục 12](#12-nâng-cấp-từ-bản-một-pc) |
| Dashboard không mở được | Dịch vụ dừng hoặc Tailscale Serve mất đường vào | `systemctl status pwnbox-web`, `tailscale serve status`, chạy lại `bash setup/setup-thinkpad.sh` |

**Mã thoát của `pwnbox`**

| Mã | Nghĩa |
|---|---|
| 0 | Xong, đã xác minh |
| 2 | Sai cú pháp hoặc config |
| 3 | Không xác định được trạng thái, không gửi lệnh |
| 4 | Hết thời gian chờ |
| 5 | Máy từ chối lệnh |
| 6 | PC đó đang bận một thao tác khác |

**Gỡ khỏi một máy Linux**

```bash
sudo rm -f /etc/sudoers.d/pwnbox-linux-control /usr/local/libexec/pwnbox-linux-control \
  /usr/local/libexec/pwnbox-linux-metrics.py /etc/pwnbox/windows-boot-id
# rồi xoá dòng có "pwnbox-linux-control" trong ~/.ssh/authorized_keys
```
