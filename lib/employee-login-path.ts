const returnPaths = new Set([
  "/inventory/pending-colors",
  "/inventory/hike-review",
]);

export function employeeLoginPath(path: string) {
  return returnPaths.has(path) ? `/login?next=${encodeURIComponent(path)}` : "/login";
}

export function employeeLoginDestination(next: string | null) {
  return next !== null && returnPaths.has(next) ? next : "/inventory";
}
