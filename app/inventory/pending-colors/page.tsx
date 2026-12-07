import { redirect } from "next/navigation";
import { getLoggedInEmployee } from "../../../lib/employee-session";
import { employeeLoginPath } from "../../../lib/employee-login-path";
import PendingColors from "./PendingColors";

export default async function PendingColorsPage() {
  if (!(await getLoggedInEmployee())) {
    redirect(employeeLoginPath("/inventory/pending-colors"));
  }

  return <PendingColors />;
}
