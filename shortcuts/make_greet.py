# 產生「Vesper 日落」「Vesper 隨機」「Vesper 晚安」捷徑（未簽名）。
# 用法：python3 make_greet.py 輸出資料夾
# 在 Mac 上用 `shortcuts sign --mode anyone --input X --output Y` 簽名後才能匯入 iPhone。
# 網站密碼不寫在檔案裡：匯入時捷徑會問一次。
import os
import plistlib
import sys
import uuid

SITE = "https://lilith-assistant.netlify.app"
OBJ = "￼"

PROMPT_SUNSET = "（天快黑了。你主動傳一則短短的訊息給他，像剛好想到他，一兩句就好。不要推薦功能，也不要問他要做什麼。）"
PROMPT_NIGHT = "（他的睡眠模式剛打開，到了平常該睡的時間，但他不一定已經要睡。用一句輕輕的、提醒的語氣問他要睡了嗎，像「要睡了嗎？」那樣，可以再補半句溫柔的話。不要說教，不要催，不要說晚安說得像他已經在睡。）"
PROMPT_RANDOM = "（你突然想到他，主動傳一則短短的訊息給他，一兩句就好。不要推薦功能，也不要問他要做什麼。）"


def U():
    return str(uuid.uuid4()).upper()


def out(uid, name):
    return {"Type": "ActionOutput", "OutputUUID": uid, "OutputName": name}


def var(name):
    return {"Type": "Variable", "VariableName": name}


def att(a):
    return {"Value": a, "WFSerializationType": "WFTextTokenAttachment"}


def tok(*parts):
    s, rng = "", {}
    for p in parts:
        if isinstance(p, str):
            s += p
        else:
            pos = len(s.encode("utf-16-le")) // 2
            rng[f"{{{pos}, 1}}"] = p
            s += OBJ
    return {"Value": {"string": s, "attachmentsByRange": rng}, "WFSerializationType": "WFTextTokenString"}


def act(ident, **params):
    return {"WFWorkflowActionIdentifier": ident, "WFWorkflowActionParameters": params}


def as_text(o):
    return dict(o, Aggrandizements=[{"Type": "WFCoercionVariableAggrandizement",
                                      "CoercionItemClass": "WFStringContentItem"}])


def build(prompt, chance, bed=False):
    A = []
    # 1. 密碼（匯入時會問）
    t_pw = U()
    A.append(act("is.workflow.actions.gettext", UUID=t_pw, WFTextActionText="請在這裡填網站密碼"))
    A.append(act("is.workflow.actions.setvariable", WFVariableName="密碼", WFInput=att(out(t_pw, "Text"))))

    # 2. 隨機版：擲 1～chance，不是 1 就結束（平均 chance 次觸發出現一次）
    if chance:
        r = U()
        A.append(act("is.workflow.actions.number.random", UUID=r,
                     WFRandomNumberMinimum=1, WFRandomNumberMaximum=chance))
        g = U()
        cond = {"WFCondition": 5, "WFConditionalActionString": "1",
                "WFInput": {"Type": "Variable", "Variable": att(as_text(out(r, "Random Number")))}}
        A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=0, **cond,
                     WFConditions={"Value": {"WFActionParameterFilterPrefix": 1,
                                             "WFActionParameterFilterTemplates": [cond]},
                                   "WFSerializationType": "WFContentPredicateTableTemplate"}))
        A.append(act("is.workflow.actions.exit"))
        A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=2, UUID=U()))

    # 晚安版：記下睡覺時間（早安時她會知道你睡多久）
    if bed:
        A.append(act("is.workflow.actions.downloadurl", UUID=U(), WFHTTPMethod="GET",
                     WFURL=tok(f"{SITE}/api/sleep?pw=", var("密碼"), "&event=bed")))

    # 3. 請她說一句
    t = U()
    A.append(act("is.workflow.actions.gettext", UUID=t, WFTextActionText=prompt))
    enc = U()
    A.append(act("is.workflow.actions.urlencode", UUID=enc, WFEncodeMode="Encode", WFInput=att(out(t, "Text"))))
    c = U()
    A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="GET",
                 WFURL=tok(f"{SITE}/api/chat?pw=", var("密碼"), "&text=", out(enc, "URL Encoded Text"))))
    txt = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))

    # 4. 只發通知，不念出來、不響
    A.append(act("is.workflow.actions.notification", WFNotificationActionTitle="Vesper",
                 WFNotificationActionBody=tok(out(txt, "Dictionary Value")),
                 WFNotificationActionSound=False))

    return {
        "WFWorkflowActions": A,
        "WFWorkflowClientVersion": "1146.14",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4251333119, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [{"ActionIndex": 0, "Category": "Parameter", "DefaultValue": "",
                                       "ParameterKey": "WFTextActionText", "Text": "Vesper 網站的密碼"}],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [],
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": False,
        "WFQuickActionSurfaces": [],
    }


if __name__ == "__main__":
    d = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(d, exist_ok=True)
    for name, wf in [("Vesper 日落", build(PROMPT_SUNSET, 0)), ("Vesper 隨機", build(PROMPT_RANDOM, 3)),
                     ("Vesper 晚安", build(PROMPT_NIGHT, 0, bed=True))]:
        with open(os.path.join(d, f"{name}-unsigned.shortcut"), "wb") as f:
            plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
        print("ok", name, len(wf["WFWorkflowActions"]), "actions")
