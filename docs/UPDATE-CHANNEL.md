# Kênh tự cập nhật cho bản fork

Bản fork này bỏ cổng thanh toán/licensing, nên **không thể** dùng thẳng kênh cập nhật của upstream. Tài liệu này giải thích lý do và quy trình phát hành.

## Cơ chế Sparkle trong app

- App dùng [Sparkle 2.9.5](https://sparkle-project.org) (SPM, xem `project.yml`).
- `SUFeedURL` trỏ tới `https://github.com/<owner>/<repo>/releases/latest/download/appcast.xml`.
- Hằng ngày app tải appcast, so sánh `CFBundleVersion`; nếu bản mới hơn thì tải zip, kiểm tra chữ ký rồi cài nền (cài ngay khi thoát app). Người dùng cũng bấm được **Check for Updates…** trong menu.
- Sparkle chỉ chấp nhận bản cập nhật khi **một trong hai** điều đúng:
  1. Chữ ký **EdDSA** của file zip khớp với public key nhúng trong app (`SUPublicEDKey`), **hoặc**
  2. Chữ ký **Apple code signing** của app mới khớp designated requirement của app đang chạy (cùng chứng chỉ/team).

## Vì sao bản fork cần kênh riêng

Bản official 2.1.0 nhúng public key của Wodiom và feed của Wodiom. Nếu bản fork giữ nguyên hai giá trị đó:

- appcast của Wodiom vẫn hợp lệ với key trong app → Sparkle tải và cài **bản official 2.1.0**;
- bản cài đè lên fork, patch no-licensing **biến mất** sau lần khởi động kế tiếp.

Chưa kể nhánh code signing: app fork trên máy này ký bằng `Apple Development` (team `DVCPG68JM5`), khác team của bản official, nên không thể “thừa kế” bản cập nhật upstream qua nhánh code signing.

Vì vậy fork dùng:

- **public key EdDSA riêng** (đã có sẵn trong login keychain của máy này, public key `8kUV4aTGwsa0DCKCuD95fQZCoFPTqA2C504Lb1B5n28=`);
- **feed riêng** trên GitHub repo của fork (`SmithWinter/Viaduct-app` mặc định);
- phiên bản fork có dạng `<upstream>.<n>` (ví dụ `2.1.0.1`) để luôn lớn hơn bản upstream cùng loại — Sparkle so sánh `CFBundleVersion` theo số.

> Bản fork **không thể tự chuyển** từ bản official đã cài: bản official không tin key của fork. Người dùng phải cài DMG của fork **một lần bằng tay**; từ đó mọi bản mới trong kênh fork được Sparkle tự cập nhật bình thường. Bundle id vẫn giữ `com.magicelk235.viaduct`, nên bản fork thay thế bản official trên máy.

## Chuẩn bị

- `gh` đã đăng nhập một tài khoản có quyền push lên repo fork.
- Xcode + `xcodegen`.
- Sparkle private key nằm trong login keychain (service `https://sparkle-project.org`). Máy này có sẵn key với account `vibebookworm`; các bản Sparkle mới mặc định account `ed25519`, script tự dò.

## Thiết lập kênh (chạy một lần)

```bash
scripts/setup-update-channel.sh SmithWinter/Viaduct-app
```

Script sẽ:

1. đọc public key EdDSA từ keychain (hoặc tạo key mới nếu chưa có);
2. ghi `SUFeedURL` + `SUPublicEDKey` vào `project.yml`, chạy `xcodegen` và kiểm tra `Info.plist`;
3. ghi `update-channel.env` (`RELEASE_REPO`, `SPARKLE_KEY_ACCOUNT`, `SPARKLE_PUBLIC_ED_KEY`);
4. thêm remote `fork` và commit cấu hình.

Nếu keychain hỏi quyền truy cập private key khi build/generate_appcast, chọn **Always Allow**.

## Phát hành một bản theo tag upstream

```bash
# 1. Lấy tag mới nhất của upstream, áp patch no-licensing, build + ký
scripts/sync-upstream.sh --publish

# hoặc chỉ build để kiểm tra, chưa upload:
scripts/sync-upstream.sh
```

`sync-upstream.sh` làm lần lượt:

- fetch tag từ `https://github.com/Wodiom/Viaduct-app`;
- tạo lại branch `no-licensing` trên tag đó;
- áp `fork/patches/0001-remove-payment-gate-and-licensing.patch` bằng `git am -3`;
- tự xử lý xung đột modify/delete (giữ phía xóa file — đúng ý patch);
- đặt version `<upstream>.<n>`, cập nhật feed/key, chạy `xcodegen`, commit;
- `--publish`: gọi `scripts/publish-release.sh` → build `--local`, push branch + tag, tạo GitHub release kèm `Viaduct-<version>.zip` và `appcast.xml`.

### Khi còn xung đột

Nếu script dừng với mã thoát 3 và in danh sách file, hãy sửa thủ công các file đó rồi:

```bash
git add -A
GIT_EDITOR=true git am --continue
scripts/sync-upstream.sh --resume
```

`--resume` tiếp tục từ branch đã có, không fetch/checkout lại.

### Kiểm tra appcast sau khi phát hành

```bash
curl -fsSL https://github.com/SmithWinter/Viaduct-app/releases/latest/download/appcast.xml | head
```

Appcast phải chứa đúng `sparkle:edSignature` và URL tải về trong `releases/download/v<version>/`.

## Hạn chế của đường signing hiện tại

Máy này chỉ có chứng chỉ **Apple Development**, không có **Developer ID Application** và chưa cấu hình notary. Vì vậy:

- bản build qua `--local` **không notarize**: trên Mac khác Gatekeeper sẽ cảnh báo lần đầu (bấm chuột phải → Open);
- DMG và zip không được staple ticket notarization;
- để phát hành rộng rãi, cần tài khoản Apple Developer trả phí, chứng chỉ Developer ID, và chạy `release.sh` (không `--local`) với `xcrun notarytool store-credentials viaduct-notary ...`.

Sparkle vẫn hoạt động qua nhánh EdDSA, nên tự cập nhật trên chính máy này không bị ảnh hưởng.

## Lùi phiên bản (rollback)

Sparkle chỉ tự cài bản có `CFBundleVersion` **cao hơn**; không có cơ chế tự hạ cấp. Nếu cần lùi:

```bash
gh release delete v2.1.0.1 -R SmithWinter/Viaduct-app --yes
git push fork :refs/tags/v2.1.0.1
```

Rồi cài tay bản thấp hơn từ DMG. Không nên để appcast trỏ tới bản thấp hơn bản đang chạy — Sparkle sẽ bỏ qua.
