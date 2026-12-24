// 隔空投放（AirPlay）按钮
//
// 2026-11-11：用户要求「隔空投放」。AVRoutePickerView 是系统唯一可用的
// AirPlay 路由选择控件（点击弹出设备列表，和 Apple Music 一样）。
// 它是原生视图，所以放在 WebView 上层，只在全屏播放页显示。
#if os(iOS)
import UIKit
import AVKit
import MediaPlayer

@MainActor
final class AirPlayBridge {
    static let shared = AirPlayBridge()
    private var picker: MPVolumeView?
    private var iconView: UIImageView?

    func install(in host: UIView) {
        // ⚠️ 2026-11-12：原来用 AVRoutePickerView，它会把「视频/投屏」路由也列出来，
        //    选电脑后对方按视频播（用户反馈）。MPVolumeView 的路由按钮是**纯音频**的
        //    隔空播放选择器（Apple Music 早期就是它），不会再出现视频路由。
        let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.showsRouteButton = true
        v.showsVolumeSlider = false
        v.tintColor = .white
        v.alpha = 0
        v.isUserInteractionEnabled = false
        host.addSubview(v)
        picker = v

        // 系统 SF Symbol 的**音频 AirPlay 图标**（1:1 原样），盖在透明可点的路由按钮上。
        // 不点就拦不到手势（isUserInteractionEnabled = false），点击仍然落到下面的 MPVolumeView。
        let conf = UIImage.SymbolConfiguration(pointSize: 22, weight: .light)
        let img = UIImage(systemName: "airplayaudio", withConfiguration: conf)
        let iv = UIImageView(image: img)
        iv.contentMode = .center
        iv.isUserInteractionEnabled = false
        iv.alpha = 0
        iv.tintColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.62)
                : UIColor.black.withAlphaComponent(0.55)
        }
        host.addSubview(iv)
        iconView = iv
    }

    /// 网页上报槽位中心点（CSS 像素 = 视图坐标），原生按钮跟着走，保证和图标并排
    func anchor(x: Double, y: Double) {
        guard let picker, let host = picker.superview else { return }
        picker.frame = CGRect(x: x - 22, y: y - 22, width: 44, height: 44)
        iconView?.frame = picker.frame
        host.bringSubviewToFront(picker)
        if let iv = iconView { host.bringSubviewToFront(iv) }
    }

    /// 把系统 airplayaudio 符号渲染成 PNG 蒙版（data URL），交给网页那层画。
    /// 目的：图标必须和工具栏是一个整体（跟着版式一起缩放/过渡），
    /// 但又要 1:1 是系统符号的造型 —— 网页自己画 SVG 画不像（用户反馈像顶帽子）。
    /// 网页用 -webkit-mask-image 铺这个 PNG，再用 currentColor 上色。
    func symbolMaskDataURL(pointSize: CGFloat = 26) -> String? {
        let conf = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        guard let img = UIImage(systemName: "airplayaudio", withConfiguration: conf)?
            .withRenderingMode(.alwaysOriginal) else { return nil }
        let size = CGSize(width: ceil(img.size.width) + 4, height: ceil(img.size.height) + 4)
        let r = UIGraphicsImageRenderer(size: size, format: {
            let f = UIGraphicsImageRendererFormat.default()
            f.scale = 3
            f.opaque = false
            return f
        }())
        let out = r.image { ctx in
            img.draw(in: CGRect(x: 2, y: 2, width: img.size.width, height: img.size.height))
        }
        guard let data = out.pngData() else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }

    /// 全屏播放页打开/关闭时由网页通过桥接调用
    /// ⚠️ 2026-11-12：MPVolumeView 路由按钮画的是系统图标（选到电脑时是「投屏」那个），
    ///   用户要音频隔空播放的图标。所以原生按钮改成**近乎透明但可点**（alpha 0.02，
    ///   UIKit 在 alpha <= 0.01 时会放弃命中测试，所以不能直接设 0），
    ///   图标由网页那层自己画（AirPlay 箭头），两者叠在同一位置。
    func setVisible(_ on: Bool) {
        guard let picker else { return }
        if on {
            // ⚠️ 2026-11-12：图标改由网页那层画（它才跟工具栏是一个整体，
            //    会跟着版式动画/缩放一起动）。原生这一层只保留透明可点区域。
            UIView.animate(withDuration: 0.2) {
                self.picker?.alpha = 0.02
                self.iconView?.alpha = 0
            }
        } else {
            // 隐藏不做动画：打开歌单/菜单时它应该「立刻消失」，而不是慢慢淡掉
            picker.alpha = 0
            iconView?.alpha = 0
        }
        picker.isUserInteractionEnabled = on
    }
}
#endif
