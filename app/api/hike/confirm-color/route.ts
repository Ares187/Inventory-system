import { getLoggedInEmployee } from "../../../../lib/employee-session";
import { getSupabaseAdmin } from "../../../../lib/supabase-admin";

export async function POST(request: Request) {
  try {
    const employee = await getLoggedInEmployee();

    if (!employee) {
      return Response.json(
        { error: "Unauthorized" },
        { status: 401 }
      );
    }

    const body = await request.json();

    const saleItemId = Number(body.saleItemId);
    const productId = Number(body.productId);
    const specialOrder = body.specialOrder === true;

    if (
      !Number.isSafeInteger(saleItemId) ||
      saleItemId <= 0 ||
      (!specialOrder && (!Number.isSafeInteger(productId) || productId <= 0))
    ) {
      return Response.json(
        { error: "Invalid sale or product ID" },
        { status: 400 }
      );
    }

    const supabase = getSupabaseAdmin();

    // Employee identity comes from the authenticated session,
    // never from the browser request.
    const sale = { p_sale_item_id: saleItemId, p_employee_id: employee.id };
    const { data, error } = specialOrder
      ? await supabase.rpc("confirm_hike_special_order", sale)
      : await supabase.rpc("confirm_hike_sale_color", { ...sale, p_product_id: productId });

    if (error) {
      return Response.json(
        { error: error.message },
        { status: 400 }
      );
    }

    return Response.json(data);
  } catch (error) {
    console.error("Color confirmation error:", error);

    return Response.json(
      { error: "Unable to confirm color" },
      { status: 500 }
    );
  }
}