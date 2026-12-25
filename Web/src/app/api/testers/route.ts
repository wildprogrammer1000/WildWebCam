import { SESv2Client, SendEmailCommand } from "@aws-sdk/client-sesv2";
import { z } from "zod";

const registration = z.strictObject({
  os: z.enum(["iOS", "Android"]),
  name: z
    .string()
    .trim()
    .min(1)
    .max(50)
    .regex(/^[\p{L}\p{M} .'’-]+$/u)
    .regex(/\p{L}/u),
  email: z.email().max(254),
  consent: z.literal("on"),
  website: z.literal(""),
});
const privacy = z.strictObject({
  action: z.enum(["동의 철회 및 삭제", "열람", "정정"]),
  email: z.email().max(254),
  website: z.literal(""),
});
const requests = z.union([registration, privacy]);
const mail = new SESv2Client({ region: "ap-northeast-2", maxAttempts: 1 });
const fail = (status: number) => Response.json({ ok: false }, { status });

export async function POST(request: Request) {
  if (request.headers.get("origin") !== "https://wildwebcam.seungjuh.com")
    return fail(403);
  if (request.headers.get("content-type") !== "application/json")
    return fail(415);
  const length = Number(request.headers.get("content-length"));
  if (!length || length > 4096) return fail(413);
  const result = requests.safeParse(await request.json().catch(() => null));
  if (!result.success) return fail(400);
  const inbox = process.env.TESTER_INBOX;
  if (!inbox) return fail(503);
  const data = result.data;
  const { email } = data;
  const subject =
    "action" in data
      ? "개인정보 요청: " + data.action
      : data.os + " 테스터 참여 신청";
  const body =
    "action" in data
      ? [data.action, email, "본인 확인 후 처리하세요."]
      : [
          "OS: " + data.os,
          "이름: " + data.name,
          "이메일: " + email,
          "테스터 모집 및 안내를 위한 개인정보 수집에 동의했습니다.",
          "모집 종료 또는 철회 시 삭제해 주세요.",
        ];
  try {
    await mail.send(
      new SendEmailCommand({
        FromEmailAddress: "WildWebCam <testers@wildwebcam.seungjuh.com>",
        Destination: { ToAddresses: [inbox] },
        ReplyToAddresses: [email],
        Content: {
          Simple: {
            Subject: { Data: "[WildWebCam] " + subject },
            Body: { Text: { Data: body.join("\n") } },
          },
        },
      }),
      { abortSignal: AbortSignal.timeout(10000) },
    );
    return Response.json({ ok: true });
  } catch {
    console.error("Tester notification failed");
    return fail(503);
  }
}
