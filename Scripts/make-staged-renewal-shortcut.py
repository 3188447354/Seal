#!/usr/bin/env python3
"""Generate the unsigned combined Seal shortcut for a signed bundle ID."""

import argparse
import plistlib
import uuid


def uid():
    return str(uuid.uuid4()).upper()


def action(name, **params):
    return {
        "WFWorkflowActionIdentifier": name,
        "WFWorkflowActionParameters": {"UUID": uid(), **params},
    }


def output_ref(source):
    return {
        "Type": "ActionOutput",
        "OutputUUID": source["WFWorkflowActionParameters"]["UUID"],
    }


def attachment(value):
    return {"Value": value, "WFSerializationType": "WFTextTokenAttachment"}


def token(source):
    return {
        "Value": {"string": "\ufffc", "attachmentsByRange": {"{0, 1}": output_ref(source)}},
        "WFSerializationType": "WFTextTokenString",
    }


def block(kind, mode, group, **params):
    return action(
        "is.workflow.actions." + kind,
        WFControlFlowMode=mode, GroupingIdentifier=group, **params,
    )


def condition(value, group, expected=True):
    return block("conditional", 0, group,
                 WFInput={"Type": "Variable", "Variable": attachment(value)},
                 WFCondition=4, WFConditionalActionBoolean=expected)


def mobile(enabled):
    return action("is.workflow.actions.cellulardata.set",
                  OnValue=enabled, ShowWhenRun=False, operation="set")


def text_condition(value, group, expected):
    return block("conditional", 0, group,
                 WFInput={"Type": "Variable", "Variable": attachment(value)},
                 WFCondition=4, WFConditionalActionString=expected)


def variable_text(value):
    return {
        "Value": {"string": "\ufffc", "attachmentsByRange": {"{0, 1}": value}},
        "WFSerializationType": "WFTextTokenString",
    }


def workflow(bundle_id, display_name, base=None):
    icon = (base or {}).get("WFWorkflowIcon")
    if not isinstance(icon, dict):
        icon = {"WFWorkflowIconGlyphNumber": 59511, "WFWorkflowIconStartColor": 4282601983}

    def intent(name, **params):
        return action(bundle_id + "." + name, AppIntentDescriptor={
            "BundleIdentifier": bundle_id,
            "Name": display_name,
            "AppIntentIdentifier": name,
        }, OpenWhenRun=False, ShowWhenRun=False, **params)

    def finish():
        check = intent("NeedsStagedCellularRestorationIntent", token=token(begin))
        restore_group = uid()
        result = intent("FinishStagedCellularRenewalIntent", token=token(begin))
        return [
            check, condition(output_ref(check), restore_group), mobile(True),
            block("conditional", 2, restore_group),
            result, action("is.workflow.actions.output", WFOutput=attachment(output_ref(result))),
        ]

    cellular = intent("RequiresCellularRenewalIntent")
    begin = intent("BeginStagedCellularRenewalIntent")
    first = intent("ContinueCellularRenewalWorkflowIntent", token=token(begin), step="inspect", supportsOnlineRestoration=True)
    state_name = "下一步"
    state = {"Type": "Variable", "VariableName": state_name}
    advance = intent("ContinueCellularRenewalWorkflowIntent",
                     token=token(begin), step=variable_text(state), supportsOnlineRestoration=True)
    wifi = intent("RenewWiFiAndWaitIntent")
    interrupted = intent("NeedsStagedCellularRestorationIntent")
    restored = intent("ConfirmCellularRestorationIntent")
    restore_error = action("is.workflow.actions.gettext", WFTextActionText="蜂窝数据尚未恢复。请开启蜂窝数据后重试。")
    network, loop, done, offline, onlineAgain, recovery, restoreFailed = (uid() for _ in range(7))
    actions = [
        action("is.workflow.actions.comment", WFCommentActionText=(
            "使用方法\n\n"
            "手动续签：第一次请解锁 iPhone，点击运行本指令，并按提示允许权限。\n\n"
            "锁屏自动续签：打开「快捷指令 → 自动化」，选择「特定时间」，设为「立即运行」，"
            "再选「Seal 自动续签」。如果指令详情中有「允许锁定时运行」，请打开。\n\n"
            "指令会自动判断网络。有 Wi-Fi 时直接续签。只有蜂窝网络时，会短暂关闭蜂窝数据，"
            "续签后再开启。如果手动停止了指令，请检查蜂窝数据是否已开启。"
        )),
        interrupted,
        condition(output_ref(interrupted), recovery),
        mobile(True),
        restored,
        condition(output_ref(restored), restoreFailed, expected=False),
        restore_error,
        action("is.workflow.actions.output", WFOutput=attachment(output_ref(restore_error))),
        block("conditional", 2, restoreFailed),
        block("conditional", 2, recovery),
        cellular,
        condition(output_ref(cellular), network),
        begin,
        first,
        action("is.workflow.actions.setvariable", WFVariableName=state_name,
               WFInput=attachment(output_ref(first))),
        block("repeat.count", 0, loop, WFRepeatCount=4096),
        text_condition(state, done, "finish"),
        *finish(),
        block("conditional", 2, done),
        text_condition(state, offline, "offline"),
        mobile(False),
        block("conditional", 2, offline),
        text_condition(state, onlineAgain, "restore"),
        mobile(True),
        block("conditional", 2, onlineAgain),
        advance,
        action("is.workflow.actions.setvariable", WFVariableName=state_name,
               WFInput=attachment(output_ref(advance))),
        block("repeat.count", 2, loop),
        *finish(),
        block("conditional", 1, network),
        wifi,
        action("is.workflow.actions.output", WFOutput=attachment(output_ref(wifi))),
        block("conditional", 2, network),
    ]
    input_value = variable_text({"Type": "ExtensionInput"})

    def installation(step):
        return intent("CellularInstallationShortcutIntent", token=input_value, step=step)

    inspect, install, status = map(installation, ("inspect", "install", "status"))
    offline_install, poll, completed, renew = (uid() for _ in range(4))
    actions = [
        inspect,
        text_condition(output_ref(inspect), offline_install, "offline"),
        mobile(False),
        install,
        block("repeat.count", 0, poll, WFRepeatCount=900),
        action("is.workflow.actions.delay", WFDelayTime=1.0),
        status,
        text_condition(output_ref(status), completed, "finish"),
        mobile(True),
        action("is.workflow.actions.output", WFOutput=attachment(output_ref(status))),
        block("conditional", 2, completed),
        block("repeat.count", 2, poll),
        mobile(True),
        block("conditional", 2, offline_install),
        text_condition(output_ref(inspect), renew, "renew"),
        *actions,
        block("conditional", 2, renew),
    ]
    return {
        "WFQuickActionSurfaces": [],
        "WFWorkflowClientVersion": "5037.0.19",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowIcon": icon,
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["NCWidget"],
        "WFWorkflowTriggers": [],
        "WFWorkflowActions": actions,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
        "WFWorkflowName": "Seal 自动续签",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("output")
    parser.add_argument("bundle_id")
    parser.add_argument("--display-name", default="Seal 测试版")
    parser.add_argument("--base", type=argparse.FileType("rb"), help="Published unsigned workflow whose display metadata should be preserved")
    args = parser.parse_args()
    with open(args.output, "wb") as output:
        base = plistlib.load(args.base) if args.base else None
        plistlib.dump(workflow(args.bundle_id, args.display_name, base), output, fmt=plistlib.FMT_BINARY)
