import Contact from "./Contact";
import { pageMetadata } from "../seo";

export const metadata = pageMetadata(
  "/privacy",
  "개인정보 처리방침 | WildWebCam",
  "WildWebCam의 카메라 영상 전송과 기기 인증 방식, Android 및 iOS 테스트 참여 시 개인정보 처리와 삭제 방법을 안내합니다.",
);

export default function Privacy() {
  return (
    <main className="wrap block privacy">
      <a href="/">← WildWebCam</a>
      <h1>개인정보 처리방침</h1>
      <h2>카메라와 로컬 네트워크</h2>
      <p>
        스마트폰 카메라 영상은 사용자가 승인한 PC에 USB 또는 로컬 Wi-Fi로
        암호화해 전송됩니다. WildSoft 서버에는 영상이나 음성을 보내지 않습니다.
        연결 대기 중 기기명 또는 모델명이 로컬 네트워크에 표시될 수 있습니다.
        연결 인증용 공개키는 스마트폰에서 등록을 해제해 삭제할 수 있습니다.
      </p>
      <h2>Android 비공개 테스트</h2>
      <p>
        Google 그룹스와 Google Play에서 직접 참여합니다. 그룹에 가입하면 그룹
        운영자가 가입 계정의 이메일과 표시 이름을 확인할 수 있습니다. 이
        웹사이트에서는 Android 참여자의 이름이나 이메일을 입력받지 않습니다.
        테스트 참여는 Google Play에서, 그룹 가입은 Google 그룹스에서 각각 해제할
        수 있습니다.
      </p>
      <h2>iOS 테스터 신청</h2>
      <p>
        WildSoft는 신청자의 동의를 받아 운영체제, 이름, 이메일을 테스터 모집과
        초대 안내에만 이용합니다. 신청 정보는 Amazon Web Services의 서울 리전
        이메일 서비스(SES)를 거쳐 운영자의 Google Gmail 메일함으로 전달됩니다.
        웹 서비스에는 별도 신청자 데이터베이스를 두지 않습니다.
      </p>
      <p>
        모집 종료 또는 동의 철회 시 신청 메일을 삭제합니다. 수집에 동의하지
        않으면 신청할 수 없습니다. 앱 다운로드는 동의 없이 가능합니다.
      </p>
      <h2>문의 및 동의 철회</h2>
      <p>
        신청 시 사용한 이메일로 요청해 주세요. 요청 정보는 본인 확인 및 처리에만
        사용하며 처리 후 삭제합니다.
      </p>
      <Contact />
    </main>
  );
}
