import Foundation
import SwiftSignalKit
import Postbox
import MonolithTelemetry // MARK: MONOLITH
internal import TelegramApi


public enum NotificationTokenType {
    case aps(encrypt: Bool)
    case voip
}

func _internal_unregisterNotificationToken(account: Account, token: Data, type: NotificationTokenType, otherAccountUserIds: [PeerId.Id]) -> Signal<Never, NoError> {
    let mappedType: Int32
    switch type {
        case .aps:
            mappedType = 1
        case .voip:
            mappedType = 9
    }
    // MARK: MONOLITH
    MonolithTelemetry.shared.log(tag: "PUSH", "unregisterDevice send acct=\(account.peerId.id._internalGetInt64Value()) type=\(mappedType) others=\(otherAccountUserIds.count)")
    return account.network.request(Api.functions.account.unregisterDevice(tokenType: mappedType, token: hexString(token), otherUids: otherAccountUserIds.map({ $0._internalGetInt64Value() })))
    |> retryRequest
    |> ignoreValues
}

func _internal_registerNotificationToken(account: Account, token: Data, type: NotificationTokenType, sandbox: Bool, otherAccountUserIds: [PeerId.Id], excludeMutedChats: Bool) -> Signal<Bool, NoError> {
    return masterNotificationsKey(account: account, ignoreDisabled: false)
    |> mapToSignal { masterKey -> Signal<Bool, NoError> in
        let mappedType: Int32
        var keyData = Data()
        switch type {
            case let .aps(encrypt):
                mappedType = 1
                if encrypt {
                    keyData = masterKey.data
                }
            case .voip:
                mappedType = 9
                keyData = masterKey.data
        }
        var flags: Int32 = 0
        if excludeMutedChats {
            flags |= 1 << 0
        }
        // MARK: MONOLITH
        let accountUserId = account.peerId.id._internalGetInt64Value()
        MonolithTelemetry.shared.log(tag: "PUSH", "registerDevice send acct=\(accountUserId) type=\(mappedType) sandbox=\(sandbox) tokenLen=\(token.count) others=\(otherAccountUserIds.count) excludeMuted=\(excludeMutedChats)")
        return account.network.request(Api.functions.account.registerDevice(flags: flags, tokenType: mappedType, token: hexString(token), appSandbox: sandbox ? .boolTrue : .boolFalse, secret: Buffer(data: keyData), otherUids: otherAccountUserIds.map({ $0._internalGetInt64Value() })))
        |> map { _ -> Bool in
            // MARK: MONOLITH
            MonolithTelemetry.shared.log(tag: "PUSH", "registerDevice OK acct=\(accountUserId) type=\(mappedType)")
            return true
        }
        |> `catch` { error -> Signal<Bool, NoError> in
            // MARK: MONOLITH
            MonolithTelemetry.shared.log(tag: "PUSH", "registerDevice ERR acct=\(accountUserId) type=\(mappedType) code=\(error.errorCode) desc=\(error.errorDescription ?? "nil")")
            if error.errorDescription == "TOKEN_WAS_INVALIDATED" {
                return .single(false)
            } else {
                return .single(true)
            }
        }
    }
}
