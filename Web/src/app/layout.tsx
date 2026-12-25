import "pretendard/dist/web/variable/pretendardvariable-dynamic-subset.css";
import "./style.css";

export default function Layout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="ko">
      <body>{children}</body>
    </html>
  );
}
