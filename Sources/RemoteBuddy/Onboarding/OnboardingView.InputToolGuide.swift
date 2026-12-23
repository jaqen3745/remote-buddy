import AppKit
import Combine
import CoreBluetooth
import SwiftUI

extension OnboardingView {
    func voiceToolCard(for tool: OnboardingVoiceTool) -> some View {
        let isSelected = settings.onboardingVoiceTool == tool
        let action = {
            selectVoiceTool(tool)
        }
        interactionProbe?.registerAction("voice-tool.\(tool.rawValue)", action: action)
        return OnboardingVoiceToolCardView(
            iconName: voiceToolIcon(tool),
            title: localization.text(tool.titleKey),
            detail: localization.text(tool.detailKey),
            isSelected: isSelected,
            notInstalledLabel: voiceToolAvailability[tool] == .notInstalled
                ? localization.text("onboarding.voice_tool.status.not_installed")
                : nil,
            onSelect: action
        )
    }

    func inputMethodGuide(for tool: OnboardingVoiceTool) -> some View {
        let steps = inputMethodGuideSteps(for: tool)
        let selectedIndex = selectedInputMethodGuideStep.flatMap { index in
            steps.indices.contains(index) ? index : nil
        }

        return OnboardingInputMethodGuideView(
            title: localization.text("onboarding.voice_tool.guide.title"),
            detail: localization.text("onboarding.voice_tool.guide.detail"),
            otherBannerText: tool.descriptor.guideBannerDetailKey.map { localization.text($0) },
            steps: steps,
            selectedIndex: selectedIndex,
            viewedStepIDs: viewedInputMethodGuideSteps,
            viewedLabel: localization.text("onboarding.guide.viewed"),
            selectStepPrompt: localization.text("onboarding.voice_tool.guide.select_step"),
            stepTitle: { voiceToolGuideText($0) },
            onSelectStep: { index, step in
                selectedInputMethodGuideStep = index
                viewedInputMethodGuideSteps.insert(step.id)
            },
            registerProbe: { id, action in
                interactionProbe?.registerAction(id, action: action)
            }
        ) { content in
            inputMethodGuideStepContent(content)
        }
    }

    @ViewBuilder
    private func inputMethodGuideStepContent(
        _ content: OnboardingInputMethodGuideStep.Content
    ) -> some View {
        switch content {
        case let .screenshot(resourceName):
            onboardingGuideScreenshot(resourceName: resourceName)
        case let .instruction(systemImage, detailKey):
            onboardingGuideInstruction(systemImage: systemImage, detailKey: detailKey)
        case .systemFunctionKey:
            systemFunctionKeyInstruction
        case .microphoneIntegration:
            externalToolMicrophoneConfigurationCard
        }
    }

    func onboardingGuideScreenshot(resourceName: String) -> some View {
        OnboardingGuideScreenshotView(
            image: onboardingGuideImage(resourceName: resourceName),
            caption: Self.highlightedGuideText(
                voiceToolGuideText(
                    "onboarding.voice_tool.guide.screenshot." +
                        resourceName.replacingOccurrences(of: "-", with: "_")
                ),
                highlighting: voiceToolGuideShortcutDisplayName,
                fontSize: 12
            ),
            missingImageText: localization.text("onboarding.voice_tool.guide.image_missing"),
            exampleBadgeText: localization.text("onboarding.voice_tool.guide.screenshot.example_badge"),
            shortcutNotice: Self.screenshotShortcutNotice(for: resourceName).map {
                Self.highlightedGuideText(
                    voiceToolGuideText($0.localizationKey),
                    highlighting: voiceToolGuideShortcutDisplayName,
                    fontSize: 12
                )
            },
            callout: Self.screenshotShortcutCallout(for: resourceName)
        )
    }

    private func onboardingGuideInstruction(
        systemImage: String,
        detailKey: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34)
            Text(Self.highlightedGuideText(
                voiceToolGuideText(detailKey),
                highlighting: voiceToolGuideShortcutDisplayName,
                fontSize: 13
            ))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var systemFunctionKeyInstruction: some View {
        VStack(alignment: .leading, spacing: 12) {
            onboardingGuideScreenshot(resourceName: "system-fn")

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: systemFunctionKeyAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(systemFunctionKeyAvailable ? Color.green : Color.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(localization.text(
                        systemFunctionKeyAvailable
                            ? "onboarding.voice_tool.system_fn.ready"
                            : "onboarding.voice_tool.system_fn.conflict"
                    ))
                    .font(.system(size: 14, weight: .semibold))
                    Text(verbatim: localization.text("onboarding.voice_tool.system_fn.detail"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !systemFunctionKeyAvailable {
                    onboardingActionButton(id: "keyboard-settings.open") {
                        openKeyboardSettings()
                    } label: {
                        Text(verbatim: localization.text("onboarding.voice_tool.system_fn.open_settings"))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
    }

    func inputMethodGuideSteps(
        for tool: OnboardingVoiceTool
    ) -> [OnboardingInputMethodGuideStep] {
        VoiceToolRegistry.guideSteps(
            for: tool,
            voiceKeyMode: settings.selectedVoiceTrigger.voiceKeyMode
        )
    }

    var voiceToolGuideGesture: VoiceGestureMode {
        settings.selectedVoiceTrigger.voiceTapModeEnabled ? .toggle : .hold
    }

    var voiceToolGuideShortcutDisplayName: String {
        settings.selectedVoiceTrigger.voiceKeyMode.displayName(using: localization)
    }

    static func screenshotShortcutCallout(
        for resourceName: String
    ) -> OnboardingGuideScreenshotShortcutCallout? {
        VoiceToolRegistry.screenshotMetadata(for: resourceName)?.shortcutCallout
    }

    static func aspectFitRect(imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let fittedWidth = imageSize.width * scale
        let fittedHeight = imageSize.height * scale
        return CGRect(
            x: (containerSize.width - fittedWidth) / 2,
            y: (containerSize.height - fittedHeight) / 2,
            width: fittedWidth,
            height: fittedHeight
        )
    }

    static func screenshotShortcutNotice(
        for resourceName: String
    ) -> OnboardingGuideScreenshotShortcutNotice? {
        VoiceToolRegistry.screenshotMetadata(for: resourceName)?.shortcutNotice
    }

    static func highlightedGuideText(
        _ text: String,
        highlighting shortcutDisplayName: String,
        fontSize: CGFloat = 12
    ) -> AttributedString {
        var attributed = AttributedString(text)
        guard !shortcutDisplayName.isEmpty else { return attributed }

        var highlight = AttributeContainer()
        highlight[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = .red
        highlight[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .system(
            size: fontSize,
            weight: .bold
        )

        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart..<attributed.endIndex].range(of: shortcutDisplayName) {
            attributed[range].mergeAttributes(highlight)
            searchStart = range.upperBound
        }
        return attributed
    }

    func voiceToolGuideText(_ key: String) -> String {
        LocalizedMessage(key, arguments: [
            voiceToolGuideShortcutDisplayName,
            localization.text("onboarding.gesture.\(voiceToolGuideGesture.rawValue)"),
        ]).text(using: localization)
    }

    private func onboardingGuideImage(resourceName: String) -> NSImage? {
        guard let url = RemoteBuddyResourceBundle.onboardingImageURL(
            named: resourceName,
            isDark: colorScheme == .dark,
            locale: localization.locale,
            in: RemoteBuddyResourceBundle.mainOrDevelopment
        ) else {
            return nil
        }
        return OnboardingImageCache.image(at: url)
    }

    func selectVoiceTool(_ tool: OnboardingVoiceTool) {
        settings.setOnboardingVoiceTool(tool)
        AppLogger.shared.write(
            "ONBOARDING VOICE_TOOL selected=\(tool.rawValue) binding_policy=selected_voice_key"
        )
        selectedInputMethodGuideStep = nil
        viewedInputMethodGuideSteps.removeAll()
        refreshSystemFunctionKeyUsage()
        stageCurrentDocumentedPairingPlanIfPossible()
    }

    func stageCurrentDocumentedPairingPlanIfPossible() {
        guard let plan = proposedPairingPlan else { return }
        settings.beginOnboardingVoiceTrial(plan)
    }
}
private struct OnboardingGuideScreenshotView: View {
    let image: NSImage?
    let caption: AttributedString
    let missingImageText: String
    let exampleBadgeText: String
    let shortcutNotice: AttributedString?
    let callout: OnboardingGuideScreenshotShortcutCallout?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                OnboardingGuidePreviewView(
                    image: image,
                    exampleBadgeText: exampleBadgeText,
                    callout: callout
                )
                .frame(height: 260)
                .frame(maxWidth: .infinity)
                // Guide pictures are informational; clicks belong to the surrounding controls.
                .allowsHitTesting(false)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                }
            } else {
                Text(verbatim: missingImageText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
            }
            Text(caption)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let shortcutNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.red)
                        .padding(.top, 1)
                    Text(shortcutNotice)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.red.opacity(0.24), lineWidth: 1)
                }
            }
        }
    }
}

private struct OnboardingGuidePreviewView: View {
    let image: NSImage
    let exampleBadgeText: String
    let callout: OnboardingGuideScreenshotShortcutCallout?

    var body: some View {
        GeometryReader { geometry in
            let fittedRect = OnboardingView.aspectFitRect(imageSize: image.size, in: geometry.size)
            ZStack(alignment: .topLeading) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geometry.size.width, height: geometry.size.height)

                if let callout {
                    let anchorWidth = fittedRect.width * callout.trailingX
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        HStack(spacing: 3) {
                            Text(verbatim: exampleBadgeText)
                                .font(.system(size: 9.5, weight: .bold))
                                .multilineTextAlignment(.trailing)
                                .lineSpacing(1)
                                .fixedSize(horizontal: true, vertical: true)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.red.opacity(0.92), in: RoundedRectangle(cornerRadius: 5))
                        .shadow(color: Color.black.opacity(0.20), radius: 2, y: 1)
                    }
                    .frame(width: anchorWidth, alignment: .trailing)
                    .position(
                        x: fittedRect.minX + anchorWidth / 2,
                        y: fittedRect.minY + fittedRect.height * callout.centerY
                    )
                }
            }
        }
    }
}

private struct OnboardingVoiceToolCardView: View {
    let iconName: String
    let title: String
    let detail: String
    let isSelected: Bool
    let notInstalledLabel: String?
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onSelect) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if let notInstalledLabel {
                            Text(verbatim: notInstalledLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .top)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .top)
        .background(
            isSelected
                ? Color.accentColor.opacity(0.09)
                : Color.primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isSelected
                        ? Color.accentColor.opacity(0.65)
                        : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        }
    }
}

private struct OnboardingInputMethodGuideView<StepContent: View>: View {
    let title: String
    let detail: String
    let otherBannerText: String?
    let steps: [OnboardingInputMethodGuideStep]
    let selectedIndex: Int?
    let viewedStepIDs: Set<Int>
    let viewedLabel: String
    let selectStepPrompt: String
    let stepTitle: (String) -> String
    let onSelectStep: (Int, OnboardingInputMethodGuideStep) -> Void
    let registerProbe: (String, @escaping () -> Void) -> Void
    @ViewBuilder let stepContent: (OnboardingInputMethodGuideStep.Content) -> StepContent

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            if let otherBannerText {
                otherBannerSection(otherBannerText)
            }
            stepsGridSection
            selectedStepSection
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title)
                .font(.system(size: 15, weight: .semibold))
            Text(verbatim: detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func otherBannerSection(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "mic.badge.xmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
            Text(verbatim: text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor.opacity(0.18), lineWidth: 1)
        }
    }

    private var stepsGridSection: some View {
        VStack(spacing: 8) {
            ForEach(steps.indices, id: \.self) { index in
                stepButton(index: index, step: steps[index])
            }
        }
    }

    @ViewBuilder
    private var selectedStepSection: some View {
        if let selectedIndex {
            stepContent(steps[selectedIndex].content)
        } else {
            Text(verbatim: selectStepPrompt)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func stepButton(index: Int, step: OnboardingInputMethodGuideStep) -> some View {
        let isViewed = viewedStepIDs.contains(step.id)
        let isSelected = selectedIndex == index
        let action = {
            onSelectStep(index, step)
        }
        registerProbe("input-guide.\(index)", action)
        return Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                Group {
                    if isViewed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                    } else {
                        Text("\(index + 1)")
                            .font(.system(size: 12, weight: .bold))
                    }
                }
                .frame(width: 22, height: 22)
                .background(
                    isViewed
                        ? Color.green.opacity(0.16)
                        : isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                    in: Circle()
                )
                .foregroundStyle(
                    isViewed ? Color.green : isSelected ? Color.white : Color.primary
                )
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: stepTitle(step.titleKey))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                    if isViewed {
                        Text(verbatim: viewedLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .center)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.09)
                    : Color.primary.opacity(0.035),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        isSelected
                            ? Color.accentColor.opacity(0.55)
                            : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }
}
