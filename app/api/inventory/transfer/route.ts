
import { NextResponse } from "next/server";
import { getSupabaseAdmin } from "../../../../lib/supabase-admin";
import { getLoggedInEmployee } from "../../../../lib/employee-session";

const transferIdPattern = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

export async function GET(request: Request) {
  if (!(await getLoggedInEmployee())) {
    return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  }

  const storeId = Number(new URL(request.url).searchParams.get("store"));
  if (!Number.isSafeInteger(storeId) || storeId <= 0) {
    return NextResponse.json({ error: "Choose a destination store" }, { status: 400 });
  }

  const { data, error } = await getSupabaseAdmin()
    .from("stock_transfers")
    .select("id, from_store_id, product_id, quantity, checked_out_at")
    .eq("to_store_id", storeId)
    .is("checked_in_at", null)
    .order("checked_out_at");

  if (error) {
    console.error("Incoming transfers lookup failed", error);
    return NextResponse.json({ error: "Unable to load incoming transfers" }, { status: 500 });
  }

  return NextResponse.json({ transfers: data });
}

export async function POST(request: Request) {
  try {
    const employee = await getLoggedInEmployee();

    if (!employee) {
      return NextResponse.json(
        { error: "Unauthorized" },
        { status: 401 }
      );
    }

    const body = await request.json();
    if (typeof body.transferId !== "string" || !transferIdPattern.test(body.transferId)) {
      return NextResponse.json({ error: "Invalid transfer ID" }, { status: 400 });
    }

    if (body.action === "check-in") {
      if (!Number.isSafeInteger(body.storeId) || body.storeId <= 0) {
        return NextResponse.json({ error: "Choose a destination store" }, { status: 400 });
      }
      const { error } = await getSupabaseAdmin().rpc("check_in_stock_transfer", {
        p_id: body.transferId,
        p_store: body.storeId,
        p_employee: employee.id,
      });
      return error
        ? NextResponse.json({ error: error.message }, { status: 400 })
        : NextResponse.json({ success: true });
    }

    if (body.action !== "check-out") {
      return NextResponse.json({ error: "Invalid transfer action" }, { status: 400 });
    }

    const {
      fromStoreId,
      toStoreId,
      productId,
      quantity,
    } = body;

    if (
      !Number.isSafeInteger(fromStoreId) ||
      fromStoreId <= 0 ||
      !Number.isSafeInteger(toStoreId) ||
      toStoreId <= 0 ||
      !Number.isSafeInteger(productId) ||
      productId <= 0 ||
      !Number.isSafeInteger(quantity) ||
      quantity <= 0
    ) {
      return NextResponse.json(
        { error: "Invalid transfer information" },
        { status: 400 }
      );
    }

    if (fromStoreId === toStoreId) {
      return NextResponse.json(
        { error: "Select a different destination store" },
        { status: 400 }
      );
    }

    const supabase = getSupabaseAdmin();

    const { error } = await supabase.rpc(
      "check_out_stock_transfer",
      {
        p_from: fromStoreId,
        p_to: toStoreId,
        p_product: productId,
        p_quantity: quantity,
        p_id: body.transferId,
        p_employee: employee.id,
      }
    );

    if (error) {
      return NextResponse.json(
        { error: error.message },
        { status: 400 }
      );
    }

    return NextResponse.json({ success: true });
  } catch (error) {
    console.error("Transfer failed:", error);

    return NextResponse.json(
      { error: "Transfer failed" },
      { status: 500 }
    );
  }
}
