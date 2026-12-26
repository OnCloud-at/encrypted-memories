import DesignSystemCore
import PhotosCore
import SwiftUI

struct MobileLoginView: View {
    @EnvironmentObject private var sessionModel: MobileSessionModel
    @Environment(MobileSceneContext.self) private var sceneContext

    var body: some View {
        if !sessionModel.isSigningIn, IntroductionLaunch.welcomes {
            WelcomePage {
                if let error = sessionModel.errorText {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                notices
            } signIn: {
                signIn
            }
        } else {
            login
        }
    }

    private var login: some View {
        VStack(spacing: 20) {
            Spacer()

            MemoriesBrandMark(height: 72)

            VStack(spacing: 8) {
                Text(ProductBrand.displayName)
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(ProtonColor.textNorm)
                Text(sessionModel.statusText)
                    .font(.body)
                    .foregroundStyle(ProtonColor.textWeak)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            if let error = sessionModel.errorText {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            signIn
            notices
        }
        .padding(24)
        .frame(maxWidth: 460)
    }

    private var signIn: some View {
        Button {
            sessionModel.signIn(presentationAnchor: { [weak sceneContext] in sceneContext?.window })
        } label: {
            HStack(spacing: 10) {
                if sessionModel.isSigningIn {
                    ProgressView().controlSize(.small).tint(.white)
                }
                Text(
                    sessionModel.isSigningIn
                        ? String(localized: "login.waiting_button")
                        : L10n.string("login.sign_in_button")
                )
                .font(.body.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(ProtonColor.primary)
        .disabled(sessionModel.isSigningIn || sessionModel.isCheckingSession)
    }

    private var notices: some View {
        VStack(spacing: 6) {
            Text(L10n.string("login.account_requirement"))
            Text(L10n.string("brand.independence_notice"))
        }
        .font(.caption)
        .foregroundStyle(ProtonColor.textHint)
        .multilineTextAlignment(.center)
    }
}
