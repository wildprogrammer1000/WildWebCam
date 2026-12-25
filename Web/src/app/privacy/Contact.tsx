"use client";
import { useState } from "react";

export default function Contact() {
  const [message, setMessage] = useState("");
  return (
    <form
      onSubmit={async (e) => {
        e.preventDefault();
        const form = e.currentTarget;
        setMessage("전송 중…");
        try {
          const res = await fetch("/api/testers", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(Object.fromEntries(new FormData(form))),
          });
          if (!res.ok) throw Error();
          form.reset();
          setMessage("접수했습니다. 본인 확인 후 처리하겠습니다.");
        } catch {
          setMessage("접수하지 못했습니다. 잠시 후 다시 시도해 주세요.");
        }
      }}
    >
      <label>
        신청 이메일
        <input required name="email" type="email" maxLength={254} />
      </label>
      <label>
        요청 사항{" "}
        <select name="action">
          <option>동의 철회 및 삭제</option>
          <option>열람</option>
          <option>정정</option>
        </select>
      </label>
      <input hidden name="website" autoComplete="off" />
      <button className="secondary" disabled={message === "전송 중…"}>
        운영자에게 요청하기
      </button>
      <p role="status">{message}</p>
    </form>
  );
}
