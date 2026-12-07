import Cocoa

// MARK: - Trust gate

/// The registers (`category << 8 | register`) the app may write: Pulsar Fusion 1.0.5.4's write frames, minus the
/// factory reset 01/0C, the profile reset 02/05 and the unused 05/02. Nothing else ever leaves the app.
let confirmedWrites: Set<UInt16> = [0x0109, 0x0206, 0x0303, 0x0304, 0x0401, 0x0403, 0x0501, 0x0504, 0x0505,
                                    0x0603, 0x0604, 0x0605, 0x0606, 0x0702, 0x0703, 0x0704, 0x0705, 0x0805, 0x0808, 0x0809]

/// The user's opt-in to write to mice we have not tested (Settings window, off by default).
func allowUntestedMice() -> Bool { UserDefaults.standard.bool(forKey: "allowUntestedMice") }

/// Whether a request frame may be sent over `link`: nil = send. The one gate every write passes (`Dongle.transact`).
/// A pretended link (`Link.realModel`, the `--pretend-model` test aid): the real mouse is the Xlite v4, so nothing may
/// be written whose encoding differs from the Xlite's (another lift-off kind, DPI range or button set).
func writeVerdict(_ frame: [UInt8], _ link: Link, allowUntested: Bool) -> HIDError? {
    guard frame.count >= 9, frame[2] & 0x80 == 0 else { return nil }   // reads always pass
    if let real = link.realModel, let fake = link.model,
       fake.liftOff != real.liftOff || fake.dpiMax != real.dpiMax || fake.buttonIDs != real.buttonIDs { return .notSupported }
    let reg = UInt16(frame[1]) << 8 | UInt16(frame[2])
    guard confirmedWrites.contains(reg) else { return .notSupported }
    guard let model = link.model else { return .readOnly }
    switch reg {
    case 0x0805, 0x0808: if !model.hasBattery { return .notSupported }
    case 0x0809: if link.dongle != .k8LED { return .notSupported }
    case 0x0109: if !link.pollingRates.contains(where: { $0.code == frame[7] }) { return .notSupported }
    case 0x0401: if !link.buttonIDs.contains(frame[7]) { return .notSupported }
    case 0x0702:
        let ok = liftOffChoices(model.liftOff).contains { encodeLOD($0, model.liftOff) == [frame[7], frame[8]] }
        if !ok { return .notSupported }
    default: break
    }
    if model.tested { return nil }
    if reg == 0x0403 && frame[7] > 15 { return .notSupported }   // Fusion's debounce range; the Xlite keeps 0-20
    if frame[1] == 0x06 { return .readOnly }                       // macros stay view-only on untested mice
    return allowUntested ? nil : .readOnly
}

enum HIDError: Error, Equatable {
    case noDongle, writeFailed, asleep, noAnswer, verifyFailed, badValue, macroTooLong, allocateRefused
    case macroNoRoom, macroRebindFailed, macroBothCopies   // re-saving an existing macro (see saveMacro)
    case macroNoFreeID          // every macro number is in use or still bound to a button
    case macroCopyLeft(UInt16)  // a failed save whose new copy (this id) may be left: its delete was not confirmed
    case readOnly               // an untested or unknown mouse: view-only unless the user opted in (see writeVerdict)
    case notSupported           // this mouse, dongle or register cannot take that write
    case snapshotFailed         // the backup before the first change to an untested mouse could not be saved
    case mouseChanged           // the window's edit was made for another mouse than the one answering now

    /// A failed read as the user sees it: the error keeps its text ("asleep" tells them to wake the mouse), but a
    /// reply in the wrong shape or for another register (.badValue, "invalid value") is about no input of theirs.
    var readError: HIDError { self == .badValue ? .noAnswer : self }

    var text: String {
        switch self {
        case .noDongle: return L("Нет ни донгла, ни мыши по USB", "No dongle or USB mouse found")
        case .writeFailed: return L("Ошибка записи в устройство", "Write to the device failed")
        case .asleep: return L("Мышь спит", "Mouse is asleep")
        case .noAnswer: return L("Мышь не ответила", "Mouse did not answer")
        case .verifyFailed: return L("Мышь не приняла значение", "Mouse rejected the value")
        case .badValue: return L("Недопустимое значение", "Invalid value")
        case .macroTooLong: return L("Макрос не помещается в память мыши", "Macro is too long for the mouse's memory")
        case .allocateRefused: return L("Мышь не приняла макрос: он не помещается в память или её ответ потерялся",
                                        "The mouse did not take the macro: too long for its memory, or its answer was lost")
        case .macroNoRoom: return L("Новая версия не поместилась в память мыши рядом со старой (или ответ мыши потерялся); старый макрос не тронут",
                                    "The new version did not fit in the mouse's memory next to the old one (or the mouse's answer was lost); the old macro is unchanged")
        case .macroRebindFailed: return L("Не удалось перевести кнопки на новую версию макроса; кнопки и старый макрос остались как были",
                                          "Could not move the buttons to the new version; the buttons and the old macro are as they were")
        case .macroBothCopies: return L("Не удалось перевести кнопки на новую версию и вернуть их обратно: на мыши остались обе версии макроса, и обе работают. Проверь кнопки",
                                        "Could not move the buttons to the new version or back: both versions of the macro are on the mouse, and both work. Check the buttons")
        case .macroNoFreeID: return L("На мыши нет свободного номера для макроса (правке нужен ещё один, ненадолго). Удали ненужный макрос или переназначь кнопки, которые ещё указывают на удалённый",
                                      "No free macro number on the mouse (an edit briefly needs one more). Delete a macro you do not need, or reassign buttons that still point at a deleted one")
        case .readOnly: return L("Эта мышь не проверена, её настройки только для просмотра. Разрешить изменения можно в окне настроек",
                                 "This mouse is untested, its settings are view-only. You can allow changes in the Settings window")
        case .notSupported: return L("Эта мышь или донгл так не умеет", "This mouse or dongle does not support that")
        case .mouseChanged: return L("Подключена другая мышь, изменение не записано. Настройки перечитаны",
                                     "A different mouse is connected, the change was not written. The settings were re-read")
        case .snapshotFailed: return L("Не удалось сохранить резервную копию настроек, ничего не изменено",
                                       "Could not save a backup of the settings; nothing was changed")
        case .macroCopyLeft(let id): return L("Не удалось сохранить, и на мыши могла остаться недописанная копия (№\(id)): она ни к чему не привязана, если она есть в списке, удали её. Остальные макросы и кнопки не тронуты",
                                              "Saving failed, and an unfinished copy (#\(id)) may be left on the mouse: it is not bound to anything; if the list shows it, delete it. The other macros and the buttons are unchanged")
        }
    }
}

