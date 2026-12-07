import { redirect } from "next/navigation";
import { getLoggedInEmployee } from "../../../lib/employee-session";
import { employeeLoginPath } from "../../../lib/employee-login-path";
import HikeReview from "./HikeReview";

export default async function HikeReviewPage() {
  if (!(await getLoggedInEmployee())) {
    redirect(employeeLoginPath("/inventory/hike-review"));
  }

  return <HikeReview />;
}
