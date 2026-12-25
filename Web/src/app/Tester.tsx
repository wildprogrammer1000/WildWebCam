"use client";
import { useRef, useState, type FormEvent } from "react";
import { ArrowUpRight, CheckCircle2, X } from "lucide-react";

export default function Tester({ os }: { os?: "iOS" | "Android" }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [state, setState] = useState<"idle" | "sending" | "done">("idle");
  const [error, setError] = useState("");
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (state === "sending") return;
    const form = event.currentTarget;
    setError("");
    setState("sending");
    try {
      const response = await fetch("/api/testers", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(Object.fromEntries(new FormData(form))),
      });
      if (response.ok && (await response.json()).ok) {
        form.reset();
        setState("done");
        return;
      }
      setError(
        response.status === 429
          ? "신청이 많습니다. 잠시 후 다시 시도해 주세요."
          : response.status === 400
            ? "이름과 이메일 형식을 확인해 주세요."
            : "접수하지 못했습니다. 잠시 후 다시 시도해 주세요.",
      );
    } catch {
      setError("인터넷 연결을 확인하고 다시 시도해 주세요.");
    }
    setState("idle");
  }
  return (
    <>
      <button
        className={os ? "secondary" : "navCta"}
        onClick={() => {
          if (state === "done") setState("idle");
          setError("");
          dialog.current?.showModal();
        }}
      >
        테스터 참여 <ArrowUpRight size={17} />
      </button>
      <dialog ref={dialog} aria-label="모바일 테스터 참여">
        <button
          className="close"
          aria-label="닫기"
          onClick={() => dialog.current?.close()}
        >
          <X />
        </button>
        {state === "done" ? (
          <div role="status">
            <CheckCircle2 size={38} color="#008766" />
            <h2>신청이 접수됐어요</h2>
            <p>
              테스트에 참여하실 수 있게 되면 입력하신 이메일로 안내해 드립니다.
            </p>
            <button className="primary" onClick={() => dialog.current?.close()}>
              확인
            </button>
          </div>
        ) : (
          <form onSubmit={submit}>
            <h2>모바일 테스터 참여</h2>
            <p>사용하실 스마트폰과 초대를 받을 계정을 알려주세요.</p>
            <fieldset>
              <legend>운영체제 (OS)</legend>
              {["iOS", "Android"].map((value) => (
                <label key={value}>
                  <input
                    type="radio"
                    name="os"
                    value={value}
                    required
                    defaultChecked={os === value}
                  />
                  {value}
                </label>
              ))}
            </fieldset>
            <label>
              이름
              <input
                name="name"
                autoComplete="name"
                required
                maxLength={50}
                placeholder="홍길동"
              />
            </label>
            <label>
              이메일
              <input
                type="email"
                name="email"
                autoComplete="email"
                required
                maxLength={254}
                placeholder="name@example.com"
              />
            </label>
            <input name="website" hidden tabIndex={-1} autoComplete="off" />
            <label className="consent">
              <input type="checkbox" name="consent" required />
              개인정보 수집 및 이용에 동의합니다. (필수)
            </label>
            <small>
              WildSoft는 테스터 모집과 초대 안내를 위해 OS, 이름, 이메일을
              운영자 메일로 받습니다. 모집 종료 또는 동의 철회 시 삭제합니다.
              동의를 거부할 수 있으나 신청이 제한됩니다.{" "}
              <a href="/privacy" target="_blank" rel="noopener">
                <u>자세히 보기</u>
              </a>
            </small>
            {error && <p role="alert">{error}</p>}
            <button className="primary" disabled={state === "sending"}>
              {state === "sending" ? "전송 중…" : "참여 신청하기"}
            </button>
          </form>
        )}
      </dialog>
    </>
  );
}
