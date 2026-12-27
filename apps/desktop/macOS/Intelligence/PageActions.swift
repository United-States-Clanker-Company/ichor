import WebKit

/// Finds and uses controls by their visible label.
///
/// The script runs in its own content world. The page shares the document but cannot see or replace
/// these functions, and it cannot call back into Ichor.
@MainActor struct PageActions {
    struct Field: Sendable, Equatable, Codable { let label, value: String }

    /// A control as it was when it was found. Acting on it requires all of this to be unchanged.
    struct Element: Sendable, Equatable, Codable {
        let token: Int
        let role, label: String
        /// The label is for assistive technology and is not drawn.
        let hiddenLabel: Bool
        let page: String
        let href: String?
        let opensWindow, submits, discloses: Bool
        let value: String
        let refusal: String?
        let fields: [Field]
        let concealed: Int
        /// Visible fields left out of `fields`.
        let unlisted: Int
        /// Covers every field's full name and value, including the hidden and unlisted ones.
        let digest: String
        var destination: URL? { href.flatMap { URL(string: $0) } }
    }

    static let world = WKContentWorld.world(name: "org.ichor.automation")
    let view: WKWebView

    func find(_ step: AutomationStep) async throws -> Element {
        let (label, option): (String, String?) = switch step {
        case .click(let label), .submit(let label), .fill(let label, _): (label, nil)
        case .select(let label, let option): (label, option)
        default: throw Refusal("That step does not use a control.")
        }
        let json = try await call("return find(kind, label, option)", ["kind": step.kind.rawValue, "label": label, "option": option ?? NSNull()])
        guard let element = try? JSONDecoder().decode(Element.self, from: Data(json.utf8)) else {
            throw Refusal("The page gave an unexpected answer.")
        }
        return element
    }

    func act(_ step: AutomationStep, on element: Element) async throws {
        let value: String? = switch step {
        case .fill(_, let value): value
        case .select(_, let option): option
        default: nil
        }
        let encoder = JSONEncoder()
        _ = try await call("return act(kind, JSON.parse(expected), value)",
                           ["kind": step.kind.rawValue, "expected": String(decoding: encoder.encode(element), as: UTF8.self), "value": value ?? NSNull()])
    }

    func scroll(_ pages: Int) async throws {
        _ = try await call("scrollBy(0, innerHeight * 0.9 * pages); return ''", ["pages": pages])
    }

    private func call(_ body: String, _ arguments: [String: Any]) async throws -> String {
        let result: Any?
        do {
            result = try await view.callAsyncJavaScript(Self.script + body, arguments: arguments, in: nil, contentWorld: Self.world)
        } catch {
            if let reason = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String, let mark = reason.range(of: "ichor: ") {
                throw Refusal(String(reason[mark.upperBound...].prefix(300)))
            }
            throw Refusal("The page changed before the step finished.")
        }
        return result as? String ?? ""
    }

    private static let script = #"""
    const stop = reason => { throw new Error('ichor: ' + reason); };
    const known = globalThis.ichorElements ??= new Map();
    const plain = text => (text ?? '').normalize('NFKC').replace(/[\p{Cf}\p{Cc}\s]+/gu, ' ').trim();
    const same = text => plain(text).toLowerCase().replace(/\s*[*:]+$/, '');
    const all = root => [...root.querySelectorAll('*')].flatMap(el => el.shadowRoot ? [el, ...all(el.shadowRoot)] : [el]);
    const styled = el => {
      for (let at = el; at; at = at.parentElement ?? at.getRootNode().host) {
        const style = getComputedStyle(at);
        if (style.display === 'none' || Number(style.opacity) < 0.1) return false;
        if (at === el && style.visibility !== 'visible') return false;
      }
      const box = el.getBoundingClientRect();
      return el.isConnected && box.width >= 2 && box.height >= 2;
    };
    // The control must be what a person would hit at its centre, not something under an overlay.
    const reachable = el => {
      el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
      const box = el.getClientRects()[0] ?? el.getBoundingClientRect();
      const x = Math.min(innerWidth - 1, Math.max(0, box.x + box.width / 2));
      const y = Math.min(innerHeight - 1, Math.max(0, box.y + box.height / 2));
      const hit = el.getRootNode().elementFromPoint(x, y);
      return !!hit && (el === hit || el.contains(hit) || [...(el.labels ?? [])].some(l => l.contains(hit)));
    };
    const named = el => (el.getAttribute('aria-labelledby') ?? '').split(/\s+/).filter(Boolean)
      .map(id => plain(el.getRootNode().getElementById?.(id)?.innerText)).filter(Boolean).join(' ');
    const isField = el => /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName) && !/^(submit|button|image|reset)$/.test(el.type);
    // Returns the text and whether it is drawn.
    const naming = el => {
      if (isField(el)) {
        const seen = plain([...(el.labels ?? [])].filter(styled).map(l => {
          const copy = [...l.childNodes].filter(n => n !== el && !(n.contains && n.contains(el)));
          return copy.length === l.childNodes.length ? l.innerText : copy.map(n => n.innerText ?? n.textContent).join(' ');
        }).join(' ')) || named(el) || plain(el.placeholder);
        return seen ? [seen, true] : [plain(el.getAttribute('aria-label') ?? el.title), false];
      }
      const seen = plain(el.tagName === 'INPUT' ? (el.type === 'image' ? '' : el.value || (el.type === 'submit' ? 'Submit' : '')) : el.innerText);
      return seen ? [seen, true] : [plain(el.getAttribute('aria-label')) || named(el) || plain(el.alt ?? el.querySelector('img[alt]')?.alt ?? el.title), false];
    };
    const words = text => plain(text).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_\-.\[\]]+/g, ' ').toLowerCase();
    // Passwords, payment cards and one-time codes. Ichor never fills or submits these.
    const secret = el => {
      const hints = plain(el.getAttribute('autocomplete')).toLowerCase();
      const text = words([el.name, el.id, naming(el)[0], el.placeholder, el.getAttribute('aria-label')].join(' '));
      if (el.type === 'password' || /password/.test(hints) || /pass ?(word|phrase|code)|passwd|\bpwd\b|kennwort|passwort|mot de passe|contrase|senha|wachtwoord|пароль|密码|密碼|パスワード|비밀번호/.test(text)) return 'a password';
      if (/\bcc-/.test(hints) || /\b(credit|debit|payment)? ?card ?(number|no|num|holder)?\b.*(number|no|num|code|expir)|cardnumber|card num|\bcc ?(num|number|no|exp|csc|cvc|cvv)|\b(cvc|cvv|cvn|csc)2?\b|security code|expir(y|ation|es)|\bexp (date|month|year)|kartennummer|num[eé]ro de carte|n[uú]mero de tarjeta/.test(text)) return 'payment card details';
      if (/one-time-code/.test(hints) || /\bone ?time\b|\botp\b|\b(2fa|mfa|totp)\b|verification code|authenticat(ion|or) code|(sms|login|access|confirmation) code|\bpin\b/.test(text)
        || (/\bcodes?\b/.test(text) && !/\b(post|postal|post ?code|zip|promo|promotion|coupon|discount|voucher|gift|area|country|dial|colou?r|product|item|source|station|airport|booking|reference|language|currency)\b/.test(text))) return 'a one-time code';
      return null;
    };
    // A page can shadow a form's own properties with fields of the same name. Read them from the prototype.
    const formGet = (form, key) => Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, key).get.call(form);
    const formCall = (form, name, ...args) => HTMLFormElement.prototype[name].call(form, ...args);
    const candidates = kind => all(document).filter(el => {
      if (kind === 'fill') return isField(el) && el.tagName !== 'SELECT' && !/^(checkbox|radio|file|hidden|range|color)$/.test(el.type);
      if (kind === 'select') return el.tagName === 'SELECT';
      return el.matches('button, a[href], summary, input[type=submit], input[type=button], input[type=image], input[type=reset], input[type=checkbox], input[type=radio], [role=button], [role=link], [role=tab], [role=menuitem], [role=checkbox], [role=switch]');
    });
    const describe = (el, kind) => {
      const [label, drawn] = naming(el);
      const form = el.form ?? null;
      const submits = !!form && (el.type === 'submit' || el.type === 'image');
      const link = el.tagName === 'A' && /^https?:$/.test(el.protocol) && !el.hasAttribute('download');
      const target = submits ? (el.getAttribute('formtarget') || form.getAttribute('target') || document.querySelector('base[target]')?.target || '') : link ? el.target : '';
      const fields = [];
      let concealed = 0, unlisted = 0, refusal = null;
      const everything = [];
      const own = kind === 'fill' || kind === 'select' ? secret(el) : null;
      if (own) refusal = `“${label}” asks for ${own}. Fill it in yourself.`;
      if (el.disabled || el.getAttribute('aria-disabled') === 'true' || (kind === 'fill' && el.readOnly)) refusal ??= `“${label}” is turned off.`;
      if (kind === 'click' || kind === 'submit') {
        const scope = form ? [...formGet(form, 'elements')] : link ? [] : all(document);
        for (const field of scope.filter(isField)) {
          if (submits) everything.push([field.name, field.type, field.value, field.checked === true, field.files ? [...field.files].map(f => f.name + f.size) : 0]);
          if (field.type === 'hidden') { if (form) concealed++; continue; }
          const why = secret(field);
          if (why && styled(field) && (submits || field.value)) refusal ??= `This form asks for ${why}. Finish it yourself.`;
          if (!submits) continue;
          if (!styled(field)) { concealed++; continue; }
          const value = field.type === 'checkbox' || field.type === 'radio' ? (field.checked ? 'On' : 'Off')
            : field.tagName === 'SELECT' ? plain(field.selectedOptions[0]?.text) : field.value;
          if (fields.length >= 40) { unlisted++; continue; }
          fields.push({label: (naming(field)[0] || field.name || 'Unnamed field').slice(0, 80), value: value.length > 500 ? `${value.slice(0, 500)}… (${value.length - 500} more characters)` : value});
        }
      }
      if (kind === 'submit' && !submits) refusal ??= `“${label}” does not submit a form.`;
      const role = kind === 'fill' || kind === 'select' ? 'field' : submits ? 'submit button' : link ? 'link' : 'control';
      return {role, label, hiddenLabel: !drawn, page: location.href, href: submits ? (el.hasAttribute('formaction') ? el.formAction : new URL(form.getAttribute('action') || location.href, document.baseURI).href) : link ? el.href : null,
        opensWindow: !!target && !/^_(self|top|parent)$/i.test(target), submits, value: kind === 'fill' ? el.value.slice(0, 500) : '',
        // A real tab names the panel it opens, and the panel exists. Anything else has to be asked about.
        discloses: el.tagName === 'SUMMARY' || el.getAttribute('role') === 'tab' && el.getRootNode().getElementById?.(el.getAttribute('aria-controls') ?? '')?.getAttribute('role') === 'tabpanel',
        refusal, fields, concealed, unlisted, digest: JSON.stringify(everything)};
    };
    const find = (kind, label, option) => {
      const matches = candidates(kind).filter(el => same(naming(el)[0]) === same(label) && styled(el));
      if (!matches.length) stop(`Nothing you can see is labelled “${label}”.`);
      const usable = matches.filter(reachable);
      if (!usable.length) stop(`“${label}” is covered by something else.`);
      const twins = usable.every(el => el.tagName === 'A' && el.href && el.href === usable[0].href && el.target === usable[0].target);
      if (usable.length > 1 && !twins) stop(`${usable.length} controls are labelled “${label}”.`);
      const el = usable[0];
      if (kind === 'select' && [...el.options].filter(o => !o.disabled && same(o.text) === same(option)).length !== 1) stop(`“${label}” has no single option “${option}”.`);
      const token = known.size + 1;
      known.set(token, el);
      return JSON.stringify({token, ...describe(el, kind)});
    };
    const act = (kind, expected, value) => {
      const el = known.get(expected.token);
      if (!el || !styled(el) || !reachable(el)) stop('The control is no longer there.');
      const now = {token: expected.token, ...describe(el, kind)};
      for (const key of Object.keys(now)) {
        if (JSON.stringify(now[key] ?? null) !== JSON.stringify(expected[key] ?? null)
          && !(key === 'fields' && now.fields.length === expected.fields.length && now.fields.every((f, i) => f.label === expected.fields[i].label && f.value === expected.fields[i].value))) stop('The control changed after it was shown to you.');
      }
      if (now.refusal) stop(now.refusal);
      const tell = names => names.forEach(name => el.dispatchEvent(new Event(name, {bubbles: true, composed: true})));
      if (kind === 'fill') {
        el.focus({preventScroll: true});
        el.value = value;
        const kept = el.value;
        tell(['input', 'change']);
        if (kept !== value.replace(/\r\n?/g, '\n') && kept !== value.replace(/\n/g, '')) stop('The field did not accept that value.');
      } else if (kind === 'select') {
        el.selectedIndex = [...el.options].findIndex(o => !o.disabled && same(o.text) === same(value));
        tell(['input', 'change']);
      } else if (kind === 'submit') {
        if (!el.form.hasAttribute('novalidate') && !el.hasAttribute('formnovalidate') && !formCall(el.form, 'checkValidity')) stop('The form still needs something the page requires.');
        formCall(el.form, 'requestSubmit', el);
      } else {
        el.click();
      }
      return '';
    };

    """#
}
