import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var viewModel = TriShotViewModel()
    @Environment(\.scenePhase) private var scenePhase

    @State private var focusPoint: CGPoint?
    @State private var viewfinderBoundsSize: CGSize = .zero
    @State private var focusReticleScale: CGFloat = 1.25
    @State private var focusHideWorkItem: DispatchWorkItem?
    @State private var isDraggingExposure = false
    @State private var exposureDragStartEV: Float = 0.0
    @State private var showPhotoPreview = false
    @State private var showDarkroomGallery = false
    @State private var showLUTFileImporter = false
    @State private var showSettingsLUTImporter = false
    @State private var showSettingsDrawer = false
    @State private var showFilterIntensitySlider = false
    @State private var intensityAutoHideWorkItem: DispatchWorkItem?

    // Recipe save alert & Blind Film Roll action dialog
    @State private var showSaveRecipeAlert = false
    @State private var newRecipeName = ""
    @State private var showFilmRollActionDialog = false

    // Shutter dual-gesture state (tap = photo/Live, hold >= 0.35s = movie, slide up >= 55pt = lock)
    @State private var isPressingShutter = false
    @State private var didTriggerVideoHold = false
    @State private var wasLockedAtTouchDown = false
    @State private var shutterSlideUpDistance: CGFloat = 0
    @State private var shutterHoldWorkItem: DispatchWorkItem?

    @State private var livePulseOn = false
    @State private var videoRecPulseOn = false

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)
    private let lutAccent = Color(red: 0.62, green: 0.72, blue: 0.98)
    private let recordRed = Color(red: 0.94, green: 0.24, blue: 0.24)
    private let levelGreen = Color(red: 0.36, green: 0.85, blue: 0.58)
    private let bgDark = Color(red: 0.04, green: 0.04, blue: 0.045)

    private var cubeAllowedContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .data]
        if let cubeType = UTType(filenameExtension: "cube") {
            types.insert(cubeType, at: 0)
        }
        return types
    }

    private var isVolumeShutterActive: Bool {
        scenePhase == .active &&
        !showSettingsDrawer &&
        !showPhotoPreview &&
        !showDarkroomGallery &&
        !showLUTFileImporter &&
        !viewModel.shouldPresentDevelopSheet &&
        !showSaveRecipeAlert &&
        !viewModel.status.authorizationDenied &&
        !viewModel.isRecordingVideo
    }

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            // Hidden off-screen MPVolumeView bridge for hardware Volume+/Volume- shutter
            VolumeShutterHostView(
                controller: viewModel.volumeShutterController,
                isActive: isVolumeShutterActive
            )
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)

            VStack(spacing: 8) {
                topControlBar
                    .padding(.horizontal, 12)
                    .padding(.top, 4)

                viewfinderArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Floating sleek filter intensity bar (appears when user taps active film preset or custom LUT)
                if showFilterIntensitySlider && viewModel.settings.isFilterIntensityApplicable {
                    filterIntensityBar
                        .padding(.horizontal, 20)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                filmPresetStrip
                    .padding(.horizontal, 14)

                bottomShutterBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear {
            viewModel.onAppear()
            if ProcessInfo.processInfo.arguments.contains("-UITEST_OPEN_SETTINGS") && !showSettingsDrawer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showSettingsDrawer = true
                }
            }
        }
        .onDisappear {
            cancelPendingShutterHold()
            viewModel.onDisappear()
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                viewModel.onAppear()
            case .inactive, .background:
                cancelPendingShutterHold()
                viewModel.volumeShutterController.deactivate()
                if newPhase == .background {
                    showSettingsDrawer = false
                    showFilterIntensitySlider = false
                    focusPoint = nil
                    viewModel.onDisappear()
                }
            @unknown default:
                break
            }
        }
        .onChange(of: viewModel.isAEAFLocked) { locked in
            if !locked {
                scheduleFocusReticleDismiss(delay: 0.25)
            }
        }
        .onChange(of: viewModel.isRecordingLivePhoto) { recording in
            if recording {
                livePulseOn = false
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    livePulseOn = true
                }
            } else {
                livePulseOn = false
            }
        }
        .onChange(of: viewModel.isRecordingVideo) { recording in
            if recording {
                showSettingsDrawer = false
                showFilterIntensitySlider = false
                videoRecPulseOn = false
                withAnimation(.easeInOut(duration: 0.50).repeatForever(autoreverses: true)) {
                    videoRecPulseOn = true
                }
            } else {
                videoRecPulseOn = false
            }
        }
        .sheet(isPresented: $showSettingsDrawer) {
            settingsSheetView
        }
        .sheet(isPresented: $showPhotoPreview) {
            if let item = viewModel.latestPhoto {
                PhotoPreviewSheet(
                    item: item,
                    renderer: viewModel.renderer,
                    customLUTManager: viewModel.customLUTManager,
                    onOpenDarkroom: {
                        showDarkroomGallery = true
                    },
                    onSaveEdited: { source, editState, completion in
                        viewModel.saveEditedPhoto(source: source, editState: editState, completion: completion)
                    }
                )
            }
        }
        .sheet(isPresented: $showDarkroomGallery) {
            DarkroomGallerySheet(archiveStore: viewModel.darkroomStore)
        }
        .sheet(isPresented: $viewModel.shouldPresentDevelopSheet) {
            FilmRollDevelopSheet(
                rollManager: viewModel.filmRollManager,
                darkroomStore: viewModel.darkroomStore
            ) { message in
                viewModel.showToast(message, duration: 2.5)
            }
        }
        .fileImporter(
            isPresented: $showLUTFileImporter,
            allowedContentTypes: cubeAllowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                viewModel.importCustomCubeLUT(from: url)
            case .failure(let error):
                viewModel.showToast("选择文件失败：\(error.localizedDescription)", duration: 2.2)
            }
        }
        .confirmationDialog(
            "胶卷盲拍暗盒（\(viewModel.filmRollManager.counterText)）",
            isPresented: $showFilmRollActionDialog,
            titleVisibility: .visible
        ) {
            if viewModel.filmRollManager.shotCount > 0 {
                Button("立即冲洗当前胶卷（\(viewModel.filmRollManager.shotCount) 张）") {
                    viewModel.shouldPresentDevelopSheet = true
                }
            }
            Button("退卷取消（退出盲拍并清空）", role: .destructive) {
                viewModel.ejectBlindFilmRoll()
            }
            Button("继续拍摄", role: .cancel) { }
        } message: {
            Text(
                viewModel.filmRollManager.shotCount > 0
                    ? "未冲洗底片安全保存在本机暗盒中，冲洗后可一次性揭晓并批量存入相册。"
                    : "当前尚未拍摄底片，按下快门即可开始盲拍过片。"
            )
        }
    }

    // MARK: - Top Control Bar (Single Clean Row)

    private var topControlBar: some View {
        HStack(spacing: 6) {
            captureModeSwitch
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                livePhotoChip
                torchIconButton
                timerIconButton
                settingsDrawerButton
            }
        }
        .frame(height: 32)
    }

    private var captureModeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(CaptureMode.allCases) { mode in
                let isSelected = (viewModel.settings.captureMode == mode)
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                        viewModel.selectCaptureMode(mode)
                    }
                } label: {
                    Text(mode.shortTitle)
                        .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                        .foregroundColor(isSelected ? .black : .white.opacity(0.68))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? filmAmber : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isBusy)
            }
        }
        .padding(2.5)
        .background(Color.white.opacity(0.09), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 0.8)
        )
    }

    private var livePhotoChip: some View {
        let isDimmed = (viewModel.settings.captureMode == .highQuality || viewModel.filmRollManager.isBlindModeActive)
        let isActive = viewModel.settings.isLivePhotoEffectivelyActive && !viewModel.filmRollManager.isBlindModeActive
        return Button(action: viewModel.toggleLivePhoto) {
            HStack(spacing: 3) {
                Image(systemName: "livephoto")
                    .font(.system(size: 10.5, weight: isActive ? .bold : .medium))
                Text("LIVE")
                    .font(.system(size: 10.5, weight: isActive ? .bold : .semibold, design: .monospaced))
            }
            .foregroundColor(
                isDimmed ? .white.opacity(0.28) : (isActive ? filmAmber : .white.opacity(0.68))
            )
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 5.5)
            .background(
                (isActive ? filmAmber.opacity(0.16) : Color.white.opacity(isDimmed ? 0.035 : 0.06)),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    isActive ? filmAmber.opacity(0.48) : Color.white.opacity(isDimmed ? 0.06 : 0.11),
                    lineWidth: 0.8
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRecordingVideo)
    }

    private var torchIconButton: some View {
        let isOn = viewModel.status.isTorchEnabled
        return Button(action: viewModel.toggleTorch) {
            Image(systemName: isOn ? "flashlight.on.fill" : "flashlight.off.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(isOn ? filmAmber : .white.opacity(0.68))
                .frame(width: 30, height: 30)
                .background(
                    (isOn ? filmAmber.opacity(0.18) : Color.white.opacity(0.06)),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        isOn ? filmAmber.opacity(0.50) : Color.white.opacity(0.11),
                        lineWidth: 0.8
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private var timerIconButton: some View {
        let opt = viewModel.settings.timerOption
        let isActive = (opt != .off)
        return Button(action: viewModel.cycleTimerOption) {
            HStack(spacing: 2.5) {
                Image(systemName: "timer")
                    .font(.system(size: 12, weight: .semibold))
                if let badge = opt.badgeText {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                }
            }
            .foregroundColor(isActive ? filmAmber : .white.opacity(0.68))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, isActive ? 8 : 0)
            .frame(minWidth: 30, minHeight: 30)
            .background(
                (isActive ? filmAmber.opacity(0.18) : Color.white.opacity(0.06)),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    isActive ? filmAmber.opacity(0.50) : Color.white.opacity(0.11),
                    lineWidth: 0.8
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRecordingVideo)
    }

    private var settingsDrawerButton: some View {
        Button {
            dismissKeyboard()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                showSettingsDrawer.toggle()
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(showSettingsDrawer ? .black : .white.opacity(0.84))
                .frame(width: 30, height: 30)
                .background(
                    (showSettingsDrawer ? filmAmber : Color.white.opacity(0.08)),
                    in: Circle()
                )
                .overlay(
                    Circle().strokeBorder(
                        showSettingsDrawer ? filmAmber : Color.white.opacity(0.13),
                        lineWidth: 0.8
                    )
                )
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRecordingVideo)
        .accessibilityIdentifier("openSettingsButton")
    }

    // MARK: - Dedicated Settings Page Sheet (Single / Dual / Triple Camera Mode + All Camera Settings)

    private var settingsSheetView: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            VStack(spacing: 0) {
                // Header bar matching DarkroomGallerySheet / PhotoPreviewSheet aesthetic
                HStack {
                    Button {
                        dismissKeyboard()
                        showSettingsDrawer = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white.opacity(0.9))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    VStack(spacing: 2) {
                        Text("拍摄设置")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                        Text("SETTINGS · \(viewModel.settings.cameraShootingMode.fullTitle)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(filmAmber)
                    }

                    Spacer()

                    Button {
                        dismissKeyboard()
                        showSettingsDrawer = false
                    } label: {
                        Text("完成")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(filmAmber, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

                Divider().overlay(Color.white.opacity(0.09))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        // Section 1: Camera Shooting Mode (单摄 / 双摄 / 三摄)
                        settingsSectionCard {
                            cameraShootingModeDrawerSection
                        }

                        // Section 2: Layout Mode (adapts to selected camera mode)
                        settingsSectionCard {
                            layoutModeDrawerSection
                        }

                        // Section 3: Border Templates (5 边框风格)
                        settingsSectionCard {
                            frameStyleDrawerSection
                        }

                        // Section 4: Optical Texture (黑柔高光 + 胶片漏光)
                        settingsSectionCard {
                            opticalEffectsDrawerSection
                        }

                        // Section 5: Slot Order & Visual Assists
                        settingsSectionCard {
                            slotOrderAndAssistsDrawerSection
                        }

                        // Section 6: City Stamp & Cinema Subtitle (城市地点与电影字幕)
                        settingsSectionCard {
                            cityAndSubtitleDrawerSection
                        }

                        // Section 7: My Recipes (我的配方)
                        settingsSectionCard {
                            recipesDrawerSection
                        }

                        // Section 8: Custom 3D LUTs (.cube)
                        settingsSectionCard {
                            customLUTDrawerSection
                        }

                        // Section 9: Blind Film Roll Mode (胶卷盲拍)
                        settingsSectionCard {
                            blindFilmRollDrawerSection
                        }

                        // Section 10: Export Resolution
                        settingsSectionCard {
                            exportSizeDrawerSection
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                }
            }
        }
        .preferredColorScheme(.dark)
        .alert("收藏当前胶片配方", isPresented: $showSaveRecipeAlert) {
            TextField("输入配方名称（如 港风霓虹）", text: $newRecipeName)
            Button("保存") {
                let name = newRecipeName
                newRecipeName = ""
                viewModel.saveCurrentAsRecipe(name: name)
            }
            Button("取消", role: .cancel) {
                newRecipeName = ""
            }
        } message: {
            Text("将保存当前滤镜、浓淡、镜头版式、边框、黑柔、漏光与印字设置。")
        }
        .fileImporter(
            isPresented: $showSettingsLUTImporter,
            allowedContentTypes: cubeAllowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                viewModel.importCustomCubeLUT(from: url)
            case .failure(let error):
                viewModel.showToast("选择文件失败：\(error.localizedDescription)", duration: 2.2)
            }
        }
    }

    private func settingsSectionCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(13)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
            )
    }

    // Section 1: Camera Shooting Mode (单摄 / 双摄 / 三摄)
    private var cameraShootingModeDrawerSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 5) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(filmAmber)
                    Text("拍摄镜头")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.92))
                }
                Spacer()
                Text(viewModel.settings.cameraShootingMode.fullTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(filmAmber)
            }

            HStack(spacing: 8) {
                ForEach(CameraShootingMode.allCases) { mode in
                    let selected = (viewModel.settings.cameraShootingMode == mode)
                    Button {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            viewModel.selectCameraShootingMode(mode)
                        }
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: mode.systemIcon)
                                .font(.system(size: 15.5, weight: .semibold))
                            Text(mode.shortTitle)
                                .font(.system(size: 13, weight: selected ? .bold : .semibold))
                            Text(mode.subtitle)
                                .font(.system(size: 9.5, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                                .opacity(selected ? 0.78 : 0.56)
                        }
                        .foregroundColor(selected ? .black : .white.opacity(0.88))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 4)
                        .background(
                            selected ? filmAmber : Color.white.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    selected ? filmAmber : Color.white.opacity(0.11),
                                    lineWidth: selected ? 1.1 : 0.8
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isBusy)
                    .accessibilityIdentifier("cameraMode_\(mode.rawValue)")
                }
            }

            Text("单摄低功耗单画幅，双摄/三摄支持多镜头同步拍摄；机型镜头不足时将自动平滑补位。")
                .font(.system(size: 10.5))
                .foregroundColor(.white.opacity(0.46))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // Section 1: Personal Favorite Recipes
    private var recipesDrawerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("我的配方")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Button {
                    newRecipeName = ""
                    showSaveRecipeAlert = true
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("存当前参数")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 4.5)
                    .background(filmAmber, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if viewModel.recipeStore.recipes.isEmpty {
                Text("暂无收藏配方，点击右上角保存当前常用组合")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(viewModel.recipeStore.recipes) { recipe in
                            HStack(spacing: 6) {
                                Button {
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                                        viewModel.applyRecipe(recipe)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(recipe.filmPreset.swatchColor)
                                            .frame(width: 7, height: 7)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(recipe.name)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundColor(.white.opacity(0.94))
                                                .lineLimit(1)
                                            Text(recipe.summaryBadge)
                                                .font(.system(size: 9.5, weight: .medium))
                                                .foregroundColor(.white.opacity(0.52))
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        viewModel.deleteRecipe(recipe)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(.white.opacity(0.46))
                                        .frame(width: 18, height: 18)
                                        .background(Color.white.opacity(0.08), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.leading, 10)
                            .padding(.trailing, 7)
                            .padding(.vertical, 6.5)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                            )
                            .contextMenu {
                                Button(role: .destructive) {
                                    viewModel.deleteRecipe(recipe)
                                } label: {
                                    Label("删除配方", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Section 1.5: Custom .cube 3D LUT Management
    private var customLUTDrawerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("自定义调色（.cube）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Button {
                    showSettingsLUTImporter = true
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("导入 .cube")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 4.5)
                    .background(filmAmber, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if viewModel.customLUTManager.items.isEmpty {
                Text("支持导入电影调色 3D LUT（17/32/33/64/65 阶 .cube），全管线实时生效")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(viewModel.customLUTManager.items) { lut in
                            let isActive = (viewModel.settings.customLUT?.id == lut.id)
                            HStack(spacing: 6) {
                                Button {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                                        viewModel.selectCustomLUT(lut)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "cube.fill")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundColor(isActive ? filmAmber : lutAccent)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(lut.name)
                                                .font(.system(size: 12, weight: isActive ? .bold : .semibold))
                                                .foregroundColor(.white.opacity(0.94))
                                                .lineLimit(1)
                                            Text("3D LUT · \(lut.sizeBadge)")
                                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                                .foregroundColor(isActive ? filmAmber : .white.opacity(0.50))
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        viewModel.deleteCustomLUT(lut)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(.white.opacity(0.46))
                                        .frame(width: 18, height: 18)
                                        .background(Color.white.opacity(0.08), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.leading, 10)
                            .padding(.trailing, 7)
                            .padding(.vertical, 6.5)
                            .background(
                                isActive ? filmAmber.opacity(0.16) : Color.white.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(
                                        isActive ? filmAmber.opacity(0.65) : Color.white.opacity(0.12),
                                        lineWidth: 0.9
                                    )
                            )
                            .contextMenu {
                                Button(role: .destructive) {
                                    viewModel.deleteCustomLUT(lut)
                                } label: {
                                    Label("删除调色", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Section 2: Layout Mode
    private var layoutModeDrawerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("版式组合")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(viewModel.settings.layoutMode.fullTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(filmAmber)
            }

            HStack(spacing: 6) {
                ForEach(viewModel.settings.cameraShootingMode.availableLayouts) { mode in
                    let selected = (viewModel.settings.layoutMode == mode)
                    Button {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            viewModel.selectLayoutMode(mode)
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: mode.systemIcon)
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(mode.shortTitle)
                                .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .foregroundColor(selected ? .black : .white.opacity(0.84))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? filmAmber : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(selected ? filmAmber : Color.white.opacity(0.11), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isBusy)
                }
            }
        }
    }

    // Section 3: Border Templates
    private var frameStyleDrawerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("边框风格")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(viewModel.settings.frameStyle.fullTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(filmAmber)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FrameStyle.allCases) { style in
                        let selected = (viewModel.settings.frameStyle == style)
                        Button {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                viewModel.selectFrameStyle(style)
                            }
                        } label: {
                            Text(style.shortTitle)
                                .font(.system(size: 12, weight: selected ? .bold : .medium))
                                .foregroundColor(selected ? .black : .white.opacity(0.82))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6.5)
                                .background(
                                    selected ? filmAmber : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? filmAmber : Color.white.opacity(0.12),
                                        lineWidth: 0.8
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // Section 4: Black Pro-Mist & Film Light Leak
    private var opticalEffectsDrawerSection: some View {
        let mistPct = Int(round(viewModel.settings.blackMistStrength * 100.0))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("光学质感")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(mistPct > 0 ? "黑柔 \(mistPct)%" : "自然锐利")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(mistPct > 0 ? filmAmber : .white.opacity(0.48))
            }

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "aqi.medium")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(mistPct > 0 ? filmAmber : .white.opacity(0.55))
                    Text("黑柔")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }

                Slider(
                    value: Binding(
                        get: { Double(viewModel.settings.blackMistStrength) },
                        set: { viewModel.setBlackMistStrength(Float($0)) }
                    ),
                    in: 0.0...1.0
                )
                .tint(filmAmber)

                Button(action: viewModel.toggleLightLeak) {
                    HStack(spacing: 4) {
                        Image(systemName: "sun.haze.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("漏光")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(viewModel.settings.lightLeakEnabled ? .black : .white.opacity(0.80))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        viewModel.settings.lightLeakEnabled ? filmAmber : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            viewModel.settings.lightLeakEnabled ? filmAmber : Color.white.opacity(0.12),
                            lineWidth: 0.8
                        )
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // Section 5: City Stamp & Cinema Subtitle
    private var cityAndSubtitleDrawerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("城市与字幕")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Button(action: viewModel.toggleCityStamp) {
                    HStack(spacing: 4) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(cityToggleBadgeText)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(viewModel.settings.cityStampEnabled ? filmAmber : .white.opacity(0.52))
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(
                        viewModel.settings.cityStampEnabled ? filmAmber.opacity(0.16) : Color.white.opacity(0.06),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            viewModel.settings.cityStampEnabled ? filmAmber.opacity(0.45) : Color.white.opacity(0.10),
                            lineWidth: 0.8
                        )
                    )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(viewModel.settings.cinemaSubtitle.isEmpty ? .white.opacity(0.48) : filmAmber)

                TextField(
                    "电影字幕（输入中/英文短句，留空关闭）",
                    text: Binding(
                        get: { viewModel.settings.cinemaSubtitle },
                        set: { viewModel.setCinemaSubtitle($0) }
                    )
                )
                .font(.system(size: 12.5))
                .foregroundColor(.white)
                .submitLabel(.done)

                if !viewModel.settings.cinemaSubtitle.isEmpty {
                    Button {
                        viewModel.setCinemaSubtitle("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
            )
        }
    }

    private var cityToggleBadgeText: String {
        if !viewModel.settings.cityStampEnabled {
            return "城市印字：关"
        }
        if let city = viewModel.settings.cityStampText, !city.isEmpty {
            return "城市：\(city)"
        }
        return "城市印字：开"
    }

    // Section 6: Slot Order & Assists
    private var slotOrderAndAssistsDrawerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("画面顺序与辅助")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(viewModel.settings.layoutMode.orderSummary(reversed: viewModel.settings.reversedSlotOrder))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(filmAmber)
                    .lineLimit(1)
            }

            if viewModel.settings.layoutMode.supportsSlotReversal {
                let defaultSub: String = {
                    switch viewModel.settings.layoutMode {
                    case .dualFrontBack: return "后置在上"
                    case .verticalDual: return "主摄在上"
                    case .horizontalDual: return "主摄在左"
                    default: return "近→中→远"
                    }
                }()
                let reversedSub: String = {
                    switch viewModel.settings.layoutMode {
                    case .dualFrontBack: return "前置在上"
                    case .verticalDual: return "副摄在上"
                    case .horizontalDual: return "副摄在左"
                    default: return "远→中→近"
                    }
                }()
                HStack(spacing: 7) {
                    slotOrderOptionButton(
                        title: "默认顺序",
                        subtitle: defaultSub,
                        isSelected: !viewModel.settings.reversedSlotOrder
                    ) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                            viewModel.setReversedSlotOrder(false)
                        }
                    }

                    slotOrderOptionButton(
                        title: "翻转顺序",
                        subtitle: reversedSub,
                        isSelected: viewModel.settings.reversedSlotOrder
                    ) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                            viewModel.setReversedSlotOrder(true)
                        }
                    }
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                drawerToggleTile(
                    title: "日期钢印",
                    subtitle: viewModel.settings.dateStampText,
                    icon: "calendar",
                    isOn: viewModel.settings.dateStampEnabled,
                    action: viewModel.toggleDateStamp
                )
                drawerToggleTile(
                    title: "焦段印字",
                    subtitle: viewModel.settings.focalStampText,
                    icon: "camera.metering.center.weighted",
                    isOn: viewModel.settings.focalStampEnabled,
                    action: viewModel.toggleFocalStamp
                )
                drawerToggleTile(
                    title: "水平仪",
                    subtitle: "取景辅助线",
                    icon: "level",
                    isOn: viewModel.settings.horizonLevelEnabled,
                    action: viewModel.toggleHorizonLevel
                )
                drawerToggleTile(
                    title: "防糊保护",
                    subtitle: viewModel.settings.antiBlurFallbackEnabled ? "自动切主摄" : "默认真长焦",
                    icon: "scope",
                    isOn: viewModel.settings.antiBlurFallbackEnabled,
                    disabled: viewModel.settings.captureMode == .highQuality || viewModel.settings.cameraShootingMode != .triple,
                    action: viewModel.toggleAntiBlurFallback
                )
                drawerToggleTile(
                    title: "视频静音",
                    subtitle: viewModel.settings.videoMuteEnabled ? "纯视频无声" : "同步环境音",
                    icon: viewModel.settings.videoMuteEnabled ? "mic.slash.fill" : "mic.fill",
                    isOn: viewModel.settings.videoMuteEnabled,
                    action: viewModel.toggleVideoMute
                )
            }
        }
    }

    // Section 7: Blind Film Roll Mode
    private var blindFilmRollDrawerSection: some View {
        let rollMgr = viewModel.filmRollManager
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("胶卷盲拍")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(rollMgr.isBlindModeActive ? "暗盒进行中 · \(rollMgr.counterText)" : "拍满整卷统一暗房冲洗")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(rollMgr.isBlindModeActive ? filmAmber : .white.opacity(0.50))
            }

            if rollMgr.isBlindModeActive {
                HStack(spacing: 8) {
                    if rollMgr.shotCount > 0 {
                        Button {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                showSettingsDrawer = false
                            }
                            viewModel.shouldPresentDevelopSheet = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "film.stack")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("立即冲洗 (\(rollMgr.shotCount) 张)")
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8.5)
                            .background(filmAmber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        viewModel.ejectBlindFilmRoll()
                    } label: {
                        Text("退卷退出")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.84))
                            .frame(maxWidth: rollMgr.shotCount > 0 ? nil : .infinity)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8.5)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 8) {
                    Button {
                        viewModel.loadBlindFilmRoll(capacity: 12)
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            showSettingsDrawer = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "film")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(filmAmber)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("装入 12 张卷")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.92))
                                Text("轻体验 · 盲拍过片")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.white.opacity(0.48))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.loadBlindFilmRoll(capacity: 24)
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                            showSettingsDrawer = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "film.stack")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(filmAmber)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("装入 24 张卷")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.92))
                                Text("经典胶卷 · 完整仪式")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.white.opacity(0.48))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // Section 8: Export Resolution
    private var exportSizeDrawerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("出图尺寸")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.68))
                Spacer()
                Text(viewModel.settings.exportSize.dimensionText(
                    frameStyle: viewModel.settings.frameStyle,
                    layoutMode: viewModel.settings.layoutMode,
                    spaced: true
                ))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.62))
            }

            HStack(spacing: 7) {
                ForEach(ExportSizeOption.allCases) { option in
                    let selected = (viewModel.settings.exportSize == option)
                    Button {
                        viewModel.selectExportSize(option)
                    } label: {
                        VStack(spacing: 2) {
                            Text(option.shortTitle)
                                .font(.system(size: 12.5, weight: selected ? .bold : .semibold))
                                .foregroundColor(selected ? .black : .white.opacity(0.86))
                            Text(option.subtitle)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(selected ? .black.opacity(0.72) : .white.opacity(0.50))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            selected ? filmAmber : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(selected ? filmAmber : Color.white.opacity(0.10), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func slotOrderOptionButton(
        title: String,
        subtitle: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isSelected ? .black : .white.opacity(0.58))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isSelected ? .bold : .semibold))
                        .foregroundColor(isSelected ? .black : .white.opacity(0.88))
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(isSelected ? .black.opacity(0.70) : .white.opacity(0.48))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(
                isSelected ? filmAmber : Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? filmAmber : Color.white.opacity(0.10), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private func drawerToggleTile(
        title: String,
        subtitle: String,
        icon: String,
        isOn: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(disabled ? .white.opacity(0.28) : (isOn ? filmAmber : .white.opacity(0.55)))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(disabled ? .white.opacity(0.35) : .white.opacity(0.92))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(disabled ? .white.opacity(0.24) : (isOn ? filmAmber.opacity(0.88) : .white.opacity(0.46)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                Spacer(minLength: 2)

                Circle()
                    .fill(disabled ? Color.white.opacity(0.10) : (isOn ? filmAmber : Color.white.opacity(0.18)))
                    .frame(width: 8, height: 8)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8.5)
            .background(
                (!disabled && isOn ? filmAmber.opacity(0.13) : Color.white.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        !disabled && isOn ? filmAmber.opacity(0.42) : Color.white.opacity(0.09),
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var statusDotColor: Color {
        if viewModel.status.authorizationDenied { return .red }
        if !viewModel.status.isSessionRunning { return .gray }
        switch viewModel.status.tier {
        case .tripleCam: return filmAmber
        case .dualCam: return Color(red: 0.45, green: 0.78, blue: 0.92)
        case .dualFrontBack: return Color(red: 0.68, green: 0.56, blue: 0.96)
        case .singleCam: return .white.opacity(0.65)
        }
    }

    // MARK: - Adaptive Multi-Layout Live Viewfinder

    private var viewfinderArea: some View {
        GeometryReader { geo in
            ZStack {
                if viewModel.status.authorizationDenied {
                    permissionDeniedCard
                } else {
                    let ratio = TriShotLayoutSpec.aspectRatio(
                        frameStyle: viewModel.settings.frameStyle,
                        layoutMode: viewModel.settings.layoutMode
                    )

                    ZStack {
                        TriShotMetalView(
                            renderer: viewModel.renderer,
                            isExposureDragEnabled: focusPoint != nil || viewModel.isAEAFLocked,
                            onTap: { normPt, localPt, viewSize in
                                if showFilterIntensitySlider {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        showFilterIntensitySlider = false
                                    }
                                }
                                viewfinderBoundsSize = viewSize
                                let didUnlock = viewModel.handleTapToFocus(normalizedViewPoint: normPt)
                                if didUnlock {
                                    focusHideWorkItem?.cancel()
                                    withAnimation(.easeOut(duration: 0.20)) {
                                        focusPoint = nil
                                    }
                                } else {
                                    triggerFocusAnimation(at: localPt, isLocked: false)
                                }
                            },
                            onLongPress: { normPt, localPt, viewSize in
                                if showFilterIntensitySlider {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        showFilterIntensitySlider = false
                                    }
                                }
                                viewfinderBoundsSize = viewSize
                                triggerFocusAnimation(at: localPt, isLocked: true)
                                viewModel.handleLongPressToLockAEAF(normalizedViewPoint: normPt)
                            },
                            onExposureDragBegan: {
                                focusHideWorkItem?.cancel()
                                isDraggingExposure = true
                                exposureDragStartEV = viewModel.exposureEV
                            },
                            onExposureDragChanged: { translationY in
                                let deltaEV = Float(-translationY / 68.0)
                                viewModel.setExposureEV(exposureDragStartEV + deltaEV)
                            },
                            onExposureDragEnded: {
                                isDraggingExposure = false
                                if !viewModel.isAEAFLocked {
                                    scheduleFocusReticleDismiss(delay: 2.4)
                                }
                            }
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
                        )

                        // Minimalist horizon level guide line centered in viewfinder
                        if viewModel.settings.horizonLevelEnabled &&
                           viewModel.countdownRemaining == nil {
                            HorizonLevelOverlayView(
                                service: viewModel.horizonLevelService,
                                leveledColor: levelGreen
                            )
                            .allowsHitTesting(false)
                        }

                        // Active EV indicator pill if user adjusted EV and reticle has faded out
                        if focusPoint == nil && !viewModel.isAEAFLocked && abs(viewModel.exposureEV) >= 0.05 {
                            VStack {
                                HStack {
                                    Button {
                                        viewModel.resetExposureEV()
                                    } label: {
                                        HStack(spacing: 3.5) {
                                            Image(systemName: "sun.max.fill")
                                                .font(.system(size: 9.5))
                                            Text(formatEV(viewModel.exposureEV))
                                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        }
                                        .foregroundColor(filmAmber)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(Color.black.opacity(0.65), in: Capsule())
                                        .overlay(
                                            Capsule().strokeBorder(filmAmber.opacity(0.38), lineWidth: 0.7)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.top, 14)
                                    .padding(.leading, 14)
                                    Spacer()
                                }
                                Spacer()
                            }
                        }

                        // Subtle active anti-blur crop hint
                        if viewModel.settings.captureMode == .actionSnap &&
                           viewModel.status.isTeleFallbackActive &&
                           viewModel.status.tier == .tripleCam &&
                           !viewModel.isRecordingVideo {
                            VStack {
                                HStack {
                                    Spacer()
                                    Text("防糊裁切生效中")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundColor(filmAmber)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.black.opacity(0.62), in: Capsule())
                                        .padding(.top, 14)
                                        .padding(.trailing, 14)
                                }
                                Spacer()
                            }
                            .allowsHitTesting(false)
                        }

                        // Vivid red recording timer capsule + mute button / LIVE pulse / Prominent AE/AF Lock pill
                        if viewModel.isRecordingVideo {
                            VStack {
                                HStack(spacing: 8) {
                                    HStack(spacing: 6.5) {
                                        Circle()
                                            .fill(recordRed)
                                            .frame(width: 8, height: 8)
                                            .opacity(videoRecPulseOn ? 1.0 : 0.25)
                                        Text(formatRecordingDuration(viewModel.videoRecordingDuration))
                                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                                            .foregroundColor(.white)
                                        if viewModel.isVideoRecordingLocked {
                                            Image(systemName: "lock.fill")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundColor(filmAmber)
                                        }
                                    }
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 5.5)
                                    .background(Color.black.opacity(0.76), in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(recordRed.opacity(0.72), lineWidth: 1.0)
                                    )
                                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)

                                    Button(action: viewModel.toggleVideoMute) {
                                        Image(systemName: viewModel.settings.videoMuteEnabled ? "mic.slash.fill" : "mic.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(viewModel.settings.videoMuteEnabled ? recordRed : .white)
                                            .frame(width: 30, height: 30)
                                            .background(Color.black.opacity(0.76), in: Circle())
                                            .overlay(
                                                Circle().strokeBorder(
                                                    viewModel.settings.videoMuteEnabled ? recordRed.opacity(0.68) : Color.white.opacity(0.24),
                                                    lineWidth: 1.0
                                                )
                                            )
                                            .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.top, 14)
                                Spacer()
                            }
                            .transition(.opacity)
                        } else if viewModel.isRecordingLivePhoto {
                            VStack {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(filmAmber)
                                        .frame(width: 7, height: 7)
                                        .opacity(livePulseOn ? 1.0 : 0.25)
                                    Text("LIVE 录制中")
                                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(filmAmber)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.72), in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(filmAmber.opacity(0.55), lineWidth: 0.9)
                                )
                                .padding(.top, 14)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity)
                        } else if viewModel.isAEAFLocked {
                            VStack {
                                Button {
                                    viewModel.unlockAEAF(showFeedbackToast: true)
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        focusPoint = nil
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "lock.fill")
                                            .font(.system(size: 10.5, weight: .bold))
                                        Text("AE/AF 锁定")
                                            .font(.system(size: 11.5, weight: .bold))
                                    }
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(filmAmber, in: Capsule())
                                    .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 12)
                                Spacer()
                            }
                            .transition(.scale(scale: 0.88).combined(with: .opacity))
                        }

                        // Lightweight High-Quality sequential capture progress capsule
                        if let progress = viewModel.highQualityProgress {
                            VStack {
                                VStack(spacing: 3) {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .scaleEffect(0.75)
                                            .tint(filmAmber)
                                        Text(progress.headline)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(.white)
                                    }
                                    Text("请持稳手机")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundColor(filmAmber.opacity(0.92))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(filmAmber.opacity(0.48), lineWidth: 0.9)
                                )
                                .padding(.top, 16)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity)
                        }

                        // Large elegant self-timer countdown numeral + tap-to-cancel pill
                        if let remaining = viewModel.countdownRemaining {
                            VStack(spacing: 14) {
                                Text("\(remaining)")
                                    .font(.system(size: 86, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                    .shadow(color: .black.opacity(0.65), radius: 14, y: 4)
                                    .id("countdown-\(remaining)")
                                    .transition(.scale(scale: 1.35).combined(with: .opacity))

                                Button {
                                    viewModel.cancelCountdown()
                                } label: {
                                    Text("点击取消")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.92))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 6)
                                        .background(Color.black.opacity(0.65), in: Capsule())
                                        .overlay(
                                            Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: remaining)
                        }

                        // Focus reticle + vertical little-sun exposure slider
                        if let pt = focusPoint {
                            let placeSliderOnLeft = (viewfinderBoundsSize.width > 0 && pt.x > viewfinderBoundsSize.width - 78)
                            FocusExposureOverlayView(
                                color: filmAmber,
                                exposureEV: viewModel.exposureEV,
                                isDragging: isDraggingExposure,
                                isLocked: viewModel.isAEAFLocked,
                                sliderOnLeft: placeSliderOnLeft
                            )
                            .position(clampedFocusAnchor(pt, in: viewfinderBoundsSize))
                            .scaleEffect(focusReticleScale)
                            .allowsHitTesting(false)
                        }

                        // Crisp shutter white flash
                        if viewModel.shutterFlashVisible {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.85))
                                .allowsHitTesting(false)
                        }
                    }
                    .aspectRatio(ratio, contentMode: .fit)
                    .frame(maxWidth: geo.size.width - 12, maxHeight: geo.size.height)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .animation(.spring(response: 0.28, dampingFraction: 0.85), value: viewModel.settings.frameStyle)
                    .animation(.spring(response: 0.28, dampingFraction: 0.85), value: viewModel.settings.layoutMode)
                }

                // Floating capture / toggle toast
                if let toast = viewModel.toastMessage {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(filmAmber.opacity(0.4), lineWidth: 0.8)
                            )
                            .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                            .padding(.bottom, 12)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private var permissionDeniedCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 38, weight: .light))
                .foregroundColor(filmAmber)
            Text("需要相机权限")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
            Text("TriShot 需要同时调用多摄镜头进行同步抓拍，请在系统设置中允许访问相机。")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button {
                viewModel.openSystemSettings()
            } label: {
                Text("前往系统设置")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(filmAmber, in: Capsule())
            }
            .padding(.top, 4)
        }
        .padding(24)
    }

    // MARK: - Floating Filter Intensity Bar (Pop-Up Over Active Film Preset)

    private var filterIntensityBar: some View {
        let pct = Int(round(viewModel.settings.filterIntensity * 100.0))
        return HStack(spacing: 10) {
            Text("浓淡")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.72))

            Slider(
                value: Binding(
                    get: { Double(viewModel.settings.filterIntensity) },
                    set: { newVal in
                        viewModel.setFilterIntensity(Float(newVal))
                        scheduleIntensityAutoHide()
                    }
                ),
                in: 0.0...1.0
            )
            .tint(filmAmber)

            Text("\(pct)%")
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundColor(filmAmber)
                .frame(width: 36, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.35), in: Capsule())
        .overlay(
            Capsule().strokeBorder(filmAmber.opacity(0.36), lineWidth: 0.8)
        )
    }

    // MARK: - Horizontal Film Preset & Custom .cube LUT Selector

    private var filmPresetStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FilmPreset.allCases) { preset in
                        let isSelected = (viewModel.settings.customLUT == nil && viewModel.settings.filmPreset == preset)
                        Button {
                            if isSelected {
                                if preset != .original {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                        showFilterIntensitySlider.toggle()
                                    }
                                    if showFilterIntensitySlider {
                                        scheduleIntensityAutoHide()
                                    }
                                }
                            } else {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                                    viewModel.selectFilmPreset(preset)
                                    if preset == .original {
                                        showFilterIntensitySlider = false
                                    }
                                    proxy.scrollTo("preset-\(preset.id)", anchor: .center)
                                }
                            }
                        } label: {
                            HStack(spacing: 4.5) {
                                Circle()
                                    .fill(preset.swatchColor.opacity(isSelected ? 1.0 : 0.55))
                                    .frame(width: 5.5, height: 5.5)
                                Text(preset.shortTitle)
                                    .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .white : .white.opacity(0.62))
                                    .lineLimit(1)
                                if isSelected && preset != .original && viewModel.settings.filterIntensity < 0.995 {
                                    Text("\(Int(round(viewModel.settings.filterIntensity * 100)))")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(filmAmber)
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? filmAmber.opacity(0.22) : Color.clear,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? filmAmber.opacity(0.65) : Color.clear,
                                    lineWidth: 0.9
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .id("preset-\(preset.id)")
                    }

                    // Imported Custom .cube 3D LUTs
                    ForEach(viewModel.customLUTManager.items) { lut in
                        let isSelected = (viewModel.settings.customLUT?.id == lut.id)
                        Button {
                            if isSelected {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                    showFilterIntensitySlider.toggle()
                                }
                                if showFilterIntensitySlider {
                                    scheduleIntensityAutoHide()
                                }
                            } else {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                                    viewModel.selectCustomLUT(lut)
                                    proxy.scrollTo("lut-\(lut.id.uuidString)", anchor: .center)
                                }
                            }
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "cube.fill")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundColor(isSelected ? filmAmber : lutAccent.opacity(0.75))
                                Text(lut.shortTitle)
                                    .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .white : .white.opacity(0.70))
                                    .lineLimit(1)
                                if isSelected && viewModel.settings.filterIntensity < 0.995 {
                                    Text("\(Int(round(viewModel.settings.filterIntensity * 100)))")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundColor(filmAmber)
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? filmAmber.opacity(0.22) : Color.white.opacity(0.05),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? filmAmber.opacity(0.68) : lutAccent.opacity(0.24),
                                    lineWidth: 0.9
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .id("lut-\(lut.id.uuidString)")
                    }

                    // Sleek "+ 导入" button for external .cube 3D LUT files
                    Button {
                        showLUTFileImporter = true
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .bold))
                            Text("导入")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(filmAmber)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(filmAmber.opacity(0.12), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(filmAmber.opacity(0.42), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isRecordingVideo)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .onAppear {
                if let activeLUT = viewModel.settings.customLUT {
                    proxy.scrollTo("lut-\(activeLUT.id.uuidString)", anchor: .center)
                } else {
                    proxy.scrollTo("preset-\(viewModel.settings.filmPreset.id)", anchor: .center)
                }
            }
            .onChange(of: viewModel.settings.customLUT?.id) { newLUTID in
                if let newLUTID {
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo("lut-\(newLUTID.uuidString)", anchor: .center)
                    }
                }
            }
        }
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.white.opacity(0.05), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8)
        )
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Bottom Tactile Shutter Bar (Thumbnail + Darkroom vs Blind Canister)

    private var bottomShutterBar: some View {
        HStack(alignment: .center) {
            // Left: Vintage film roll canister in blind mode, or latest thumbnail + Darkroom button
            if viewModel.filmRollManager.isBlindModeActive {
                HStack(spacing: 6) {
                    blindFilmCanisterButton
                    darkroomCompactButton
                }
                .frame(width: 110, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    latestThumbnailButton
                    darkroomEntryButton
                }
                .frame(width: 110, alignment: .leading)
            }

            Spacer()

            // Center: Tactile analog shutter button
            shutterButton
                .disabled(viewModel.status.authorizationDenied)

            Spacer()

            // Right: Hardware tier dot + focal lengths + layout/stock status
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 5.5, height: 5.5)
                    Text(viewModel.status.tier.displayBadge(for: viewModel.settings.cameraShootingMode))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                    if viewModel.status.isThermalThrottled {
                        Text("\(viewModel.status.currentFPS)fps")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }

                Text(viewModel.status.lensSummary)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if viewModel.photoPermissionDenied {
                    Button {
                        viewModel.openSystemSettings()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 10))
                            Text("开启相册权限")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(.orange)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(viewModel.settings.layoutMode.shortTitle + " · " + viewModel.settings.frameStyle.shortTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(filmAmber.opacity(0.88))
                        .lineLimit(1)
                }
            }
            .frame(width: 110, alignment: .trailing)
        }
        .frame(height: 78)
    }

    private var darkroomEntryButton: some View {
        let count = viewModel.darkroomStore.records.count
        return Button {
            guard !viewModel.isRecordingVideo else { return }
            showDarkroomGallery = true
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(count > 0 ? filmAmber : .white.opacity(0.65))
                Text(count > 0 ? "\(count)" : "暗房")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)
            }
            .frame(width: 44, height: 50)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(count > 0 ? filmAmber.opacity(0.38) : Color.white.opacity(0.13), lineWidth: 0.85)
            )
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRecordingVideo)
    }

    private var darkroomCompactButton: some View {
        Button {
            guard !viewModel.isRecordingVideo else { return }
            showDarkroomGallery = true
        } label: {
            Image(systemName: "photo.stack")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.82))
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.08), in: Circle())
                .overlay(
                    Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isRecordingVideo)
    }

    private var blindFilmCanisterButton: some View {
        let rollMgr = viewModel.filmRollManager
        return Button {
            showFilmRollActionDialog = true
        } label: {
            VStack(spacing: 5) {
                HStack(spacing: 4) {
                    Image(systemName: "film.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(filmAmber)
                    Text("盲拍")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                }

                Text(rollMgr.counterText)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(filmAmber)

                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.14))
                        Capsule()
                            .fill(filmAmber)
                            .frame(width: max(4, barGeo.size.width * rollMgr.progressFraction))
                    }
                }
                .frame(height: 3.5)
                .padding(.horizontal, 6)
            }
            .frame(width: 68, height: 64)
            .background(Color(red: 0.11, green: 0.10, blue: 0.09), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(filmAmber.opacity(0.62), lineWidth: 1.1)
            )
            .shadow(color: filmAmber.opacity(0.22), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    private var latestThumbnailButton: some View {
        Button {
            guard !viewModel.isRecordingVideo else { return }
            if viewModel.latestPhoto != nil {
                showPhotoPreview = true
            } else {
                showDarkroomGallery = true
            }
        } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.07))
                    .frame(width: 50, height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    )

                if let photo = viewModel.latestPhoto {
                    Image(uiImage: photo.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 46, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(2)

                    if photo.isVideo {
                        Image(systemName: "video.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(3.5)
                            .background(recordRed, in: Circle())
                            .padding(4)
                    } else if photo.isLivePhoto {
                        Image(systemName: "livephoto")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.black)
                            .padding(3)
                            .background(filmAmber, in: Circle())
                            .padding(4)
                    }
                } else if let latestDarkroom = viewModel.darkroomStore.records.first,
                          let latestThumb = viewModel.darkroomStore.cachedThumbnail(for: latestDarkroom) {
                    Image(uiImage: latestThumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 46, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(2)
                        .opacity(0.88)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 16, weight: .light))
                        .foregroundColor(.white.opacity(0.35))
                        .frame(width: 50, height: 64)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var shutterButton: some View {
        let isRecVideo = viewModel.isRecordingVideo
        let isRecLocked = viewModel.isVideoRecordingLocked
        let isCounting = (viewModel.countdownRemaining != nil)
        let isBlind = viewModel.filmRollManager.isBlindModeActive
        let lockProgress = min(1.0, max(0.0, shutterSlideUpDistance / 55.0))

        return ZStack {
            Circle()
                .strokeBorder(
                    isRecVideo
                        ? recordRed
                        : ((viewModel.isRecordingLivePhoto || isCounting || isBlind) ? filmAmber : Color.white.opacity(0.88)),
                    lineWidth: isRecVideo ? 4.2 : 3.5
                )
                .frame(width: isRecVideo ? 80 : 74, height: isRecVideo ? 80 : 74)
                .animation(.spring(response: 0.25, dampingFraction: 0.72), value: isRecVideo)

            if isRecVideo {
                RoundedRectangle(cornerRadius: isRecLocked ? 8 : 14, style: .continuous)
                    .fill(recordRed)
                    .frame(width: isRecLocked ? 28 : 34, height: isRecLocked ? 28 : 34)
                    .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isRecLocked)
                    .transition(.scale)
            } else {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: viewModel.settings.captureMode == .highQuality
                                ? [
                                    Color(red: 0.96, green: 0.85, blue: 0.68),
                                    Color(red: 0.84, green: 0.62, blue: 0.34)
                                ]
                                : [
                                    Color(red: 0.97, green: 0.95, blue: 0.91),
                                    Color(red: 0.87, green: 0.83, blue: 0.77)
                                ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 60, height: 60)
                    .scaleEffect(viewModel.isCapturing || isPressingShutter ? 0.86 : 1.0)
                    .animation(.spring(response: 0.20, dampingFraction: 0.68), value: viewModel.isCapturing || isPressingShutter)
            }

            if viewModel.isCapturing && !isRecVideo {
                ProgressView()
                    .tint(.black)
            } else if isCounting {
                Image(systemName: "xmark")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.black.opacity(0.82))
            }
        }
        .frame(width: 82, height: 82)
        .overlay(alignment: .top) {
            if isRecVideo && !isRecLocked {
                HStack(spacing: 5) {
                    Image(systemName: lockProgress > 0.72 ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("↑ 上滑锁定")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundColor(lockProgress > 0.72 ? .black : .white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(
                    (lockProgress > 0.72 ? filmAmber : Color.black.opacity(0.76)),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        lockProgress > 0.72 ? filmAmber : Color.white.opacity(0.24),
                        lineWidth: 0.9
                    )
                )
                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                .fixedSize()
                .offset(y: -44 - lockProgress * 14)
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.90)))
            }
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !viewModel.status.authorizationDenied else { return }

                    if !isPressingShutter {
                        isPressingShutter = true
                        didTriggerVideoHold = false
                        shutterSlideUpDistance = 0
                        wasLockedAtTouchDown = viewModel.isVideoRecordingLocked

                        guard !wasLockedAtTouchDown else { return }
                        guard viewModel.countdownRemaining == nil && !viewModel.isBusy else { return }

                        shutterHoldWorkItem?.cancel()
                        let holdWork = DispatchWorkItem {
                            guard isPressingShutter, !viewModel.isBusy, viewModel.countdownRemaining == nil else { return }
                            if viewModel.filmRollManager.isBlindModeActive {
                                return
                            }
                            didTriggerVideoHold = true
                            viewModel.startVideoRecording()
                        }
                        shutterHoldWorkItem = holdWork
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: holdWork)
                    } else if didTriggerVideoHold && viewModel.isRecordingVideo && !viewModel.isVideoRecordingLocked {
                        let upward = max(0, -value.translation.height)
                        shutterSlideUpDistance = min(upward, 76)
                        if upward >= 55 {
                            shutterSlideUpDistance = 0
                            viewModel.lockVideoRecording()
                        }
                    }
                }
                .onEnded { _ in
                    shutterHoldWorkItem?.cancel()
                    shutterHoldWorkItem = nil
                    let wasVideoHold = didTriggerVideoHold
                    let lockedAtStart = wasLockedAtTouchDown
                    isPressingShutter = false
                    didTriggerVideoHold = false
                    wasLockedAtTouchDown = false
                    shutterSlideUpDistance = 0

                    if lockedAtStart {
                        // User tapped the red square stop button while in locked recording mode
                        viewModel.stopVideoRecording()
                    } else if wasVideoHold {
                        // Stop only if user did not slide up to lock continuous recording
                        if !viewModel.isVideoRecordingLocked {
                            viewModel.stopVideoRecording()
                        }
                    } else {
                        viewModel.handleShutterTap()
                    }
                }
        )
    }

    private func cancelPendingShutterHold() {
        shutterHoldWorkItem?.cancel()
        shutterHoldWorkItem = nil
        isPressingShutter = false
        didTriggerVideoHold = false
        wasLockedAtTouchDown = false
        shutterSlideUpDistance = 0
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Intensity Popover & Focus Reticle Helpers

    private func scheduleIntensityAutoHide() {
        intensityAutoHideWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.22)) {
                showFilterIntensitySlider = false
            }
        }
        intensityAutoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func triggerFocusAnimation(at point: CGPoint, isLocked: Bool) {
        focusHideWorkItem?.cancel()
        focusPoint = point
        focusReticleScale = isLocked ? 1.38 : 1.28

        if isLocked {
            // Crisp two-stage pulse animation confirming AE/AF lock
            withAnimation(.easeOut(duration: 0.14)) {
                focusReticleScale = 0.92
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.58)) {
                    focusReticleScale = 1.06
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                withAnimation(.easeOut(duration: 0.14)) {
                    focusReticleScale = 1.0
                }
            }
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                focusReticleScale = 1.0
            }
            scheduleFocusReticleDismiss(delay: 2.4)
        }
    }

    private func scheduleFocusReticleDismiss(delay: TimeInterval) {
        focusHideWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard !isDraggingExposure && !viewModel.isAEAFLocked else { return }
            withAnimation(.easeOut(duration: 0.28)) {
                focusPoint = nil
            }
        }
        focusHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clampedFocusAnchor(_ point: CGPoint, in bounds: CGSize) -> CGPoint {
        guard bounds.width > 60, bounds.height > 100 else { return point }
        return CGPoint(
            x: max(36, min(bounds.width - 36, point.x)),
            y: max(54, min(bounds.height - 54, point.y))
        )
    }

    private func formatEV(_ ev: Float) -> String {
        if abs(ev) < 0.05 { return "0.0" }
        return String(format: "%+.1f", ev)
    }

    private func formatRecordingDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Ultra-minimalist horizon level hairline overlay (two fixed reference ticks + central rotating line).
private struct HorizonLevelOverlayView: View {
    @ObservedObject var service: HorizonLevelService
    let leveledColor: Color

    var body: some View {
        let lineColor = service.isLeveled ? leveledColor : Color.white.opacity(0.42)
        ZStack {
            HStack(spacing: 82) {
                Capsule()
                    .fill(lineColor)
                    .frame(width: 14, height: service.isLeveled ? 1.5 : 1.0)
                Capsule()
                    .fill(lineColor)
                    .frame(width: 14, height: service.isLeveled ? 1.5 : 1.0)
            }

            Capsule()
                .fill(lineColor)
                .frame(width: 68, height: service.isLeveled ? 1.6 : 1.1)
                .rotationEffect(.degrees(-service.rollDegrees))
                .shadow(color: service.isLeveled ? leveledColor.opacity(0.65) : .black.opacity(0.5), radius: service.isLeveled ? 4 : 2)
        }
        .opacity(service.isVisible ? 1.0 : 0.0)
        .animation(.easeOut(duration: 0.14), value: service.isLeveled)
        .animation(.easeInOut(duration: 0.22), value: service.isVisible)
    }
}

/// Minimalist amber focus box paired with an adjacent vertical "little sun" EV slider.
private struct FocusExposureOverlayView: View {
    let color: Color
    let exposureEV: Float
    let isDragging: Bool
    let isLocked: Bool
    let sliderOnLeft: Bool

    private let trackHeight: CGFloat = 86

    private var evFraction: CGFloat {
        let normalized = CGFloat(max(-2.0, min(2.0, exposureEV)) / 2.0)
        return -normalized * 0.5
    }

    private var evText: String {
        if abs(exposureEV) < 0.05 { return "0.0" }
        return String(format: "%+.1f", exposureEV)
    }

    var body: some View {
        ZStack {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(color, lineWidth: isLocked ? 2.0 : 1.4)
                    .frame(width: isLocked ? 62 : 58, height: isLocked ? 62 : 58)
                if isLocked {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .strokeBorder(color.opacity(0.55), lineWidth: 1.0)
                        .frame(width: 50, height: 50)
                }
                Circle()
                    .fill(color.opacity(0.85))
                    .frame(width: 4, height: 4)
            }
            .shadow(color: .black.opacity(0.55), radius: 4)

            exposureSliderBar
                .offset(x: sliderOnLeft ? -50 : 50)
        }
    }

    private var exposureSliderBar: some View {
        let sunYOffset = evFraction * (trackHeight - 16)
        let showTrack = isDragging || isLocked || abs(exposureEV) >= 0.05

        return VStack(spacing: 4) {
            ZStack {
                Capsule()
                    .fill(color.opacity(showTrack ? 0.58 : 0.32))
                    .frame(width: 1.5, height: trackHeight)

                Rectangle()
                    .fill(color.opacity(0.65))
                    .frame(width: 6, height: 1)

                Image(systemName: "sun.max.fill")
                    .font(.system(size: isDragging ? 15 : 13.5, weight: .semibold))
                    .foregroundColor(color)
                    .padding(2)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .offset(y: sunYOffset)
            }
            .frame(width: 24, height: trackHeight)

            Text(evText)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(color)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(Color.black.opacity(0.65), in: Capsule())
                .opacity(showTrack ? 1.0 : 0.72)
        }
        .shadow(color: .black.opacity(0.55), radius: 3)
    }
}
