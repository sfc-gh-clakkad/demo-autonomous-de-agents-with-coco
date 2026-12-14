CREATE OR REPLACE PROCEDURE LOAD_ORDERS_SP()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
  cutoff DATE;
BEGIN
  cutoff := DATEADD('day', -1, CURRENT_DATE());
  INSERT INTO DAILY_ORDER_TOTALS (order_date, total_amount)
    SELECT order_date, SUM(amount)
    FROM RAW_ORDERS
    WHERE order_date >= cutoff
    GROUP BY order_date;
  RETURN 'ok';
END;
$$;
