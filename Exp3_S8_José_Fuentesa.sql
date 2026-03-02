
-- CASO 1

CREATE OR REPLACE TRIGGER TRG_ACTUALIZA_TOTAL_CONSUMOS
AFTER INSERT OR UPDATE OR DELETE ON CONSUMO
FOR EACH ROW
BEGIN

    --  suma nuevo consumo
    IF INSERTING THEN
        UPDATE TOTAL_CONSUMOS
        SET monto_total_consumo = NVL(monto_total_consumo,0) + :NEW.monto
        WHERE id_huesped = :NEW.id_huesped;

    --  ajusta diferencia
    ELSIF UPDATING THEN

        IF :OLD.id_huesped = :NEW.id_huesped THEN
            UPDATE TOTAL_CONSUMOS
            SET monto_total_consumo = NVL(monto_total_consumo,0)
                                      + (:NEW.monto - :OLD.monto)
            WHERE id_huesped = :NEW.id_huesped;
        ELSE
            UPDATE TOTAL_CONSUMOS
            SET monto_total_consumo = NVL(monto_total_consumo,0)
                                      - :OLD.monto
            WHERE id_huesped = :OLD.id_huesped;

            UPDATE TOTAL_CONSUMOS
            SET monto_total_consumo = NVL(monto_total_consumo,0)
                                      + :NEW.monto
            WHERE id_huesped = :NEW.id_huesped;
        END IF;

    ---descuenta consumo eliminado
    ELSIF DELETING THEN
        UPDATE TOTAL_CONSUMOS
        SET monto_total_consumo = NVL(monto_total_consumo,0)
                                  - :OLD.monto
        WHERE id_huesped = :OLD.id_huesped;
    END IF;

END;
/
-------------------------------------------------------------------------

-------------------------------------------------------------------------
-- BLOQUE DE PRUEBA DEL TRIGGER
-------------------------------------------------------------------------

DECLARE
    v_max_id NUMBER;
BEGIN
    SELECT MAX(id_consumo) INTO v_max_id FROM CONSUMO;

    INSERT INTO CONSUMO (id_consumo, id_huesped, id_reserva, monto)
    VALUES (v_max_id + 1, 340006, 1587, 150);

    DELETE FROM CONSUMO WHERE id_consumo = 11473;

    UPDATE CONSUMO SET monto = 95 WHERE id_consumo = 10688;

    COMMIT;
END;
/



-- PACKAGE DE COBRANZA


CREATE OR REPLACE PACKAGE PKG_COBRANZA IS
    FUNCTION fn_monto_tours(p_id_huesped NUMBER) RETURN NUMBER;
END PKG_COBRANZA;
/
-------------------------------------------------------------------------

CREATE OR REPLACE PACKAGE BODY PKG_COBRANZA IS

    FUNCTION fn_monto_tours(p_id_huesped NUMBER) RETURN NUMBER IS
        v_total NUMBER := 0;
    BEGIN
        SELECT NVL(SUM(t.valor_tour * ht.num_personas),0)
        INTO v_total
        FROM HUESPED_TOUR ht
        JOIN TOUR t ON ht.id_tour = t.id_tour
        WHERE ht.id_huesped = p_id_huesped;

        RETURN v_total;

    EXCEPTION
        WHEN OTHERS THEN
            RETURN 0;
    END fn_monto_tours;

END PKG_COBRANZA;
/



-- FUNCIÓN: OBTENER AGENCIA


CREATE OR REPLACE FUNCTION fn_obtener_agencia(p_id_reserva NUMBER)
RETURN VARCHAR2 IS
    v_nom_agencia VARCHAR2(100);
BEGIN
    SELECT a.nom_agencia
    INTO v_nom_agencia
    FROM RESERVA r
    JOIN AGENCIA a ON r.id_agencia = a.id_agencia
    WHERE r.id_reserva = p_id_reserva;

    RETURN v_nom_agencia;

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        INSERT INTO REG_ERRORES (id_error, subprograma, mensaje_error)
        VALUES (sq_error.NEXTVAL,
                'fn_obtener_agencia',
                'No se encontró agencia para reserva ' || p_id_reserva);

        RETURN 'NO REGISTRA AGENCIA';

    WHEN OTHERS THEN
        INSERT INTO REG_ERRORES (id_error, subprograma, mensaje_error)
        VALUES (sq_error.NEXTVAL,
                'fn_obtener_agencia',
                SQLERRM);

        RETURN 'NO REGISTRA AGENCIA';
END;
/

-- FUNCIÓN: MONTO CONSUMOS


CREATE OR REPLACE FUNCTION fn_monto_consumos(p_id_huesped NUMBER)
RETURN NUMBER IS
    v_monto NUMBER := 0;
BEGIN
    SELECT NVL(monto_total_consumo,0)
    INTO v_monto
    FROM TOTAL_CONSUMOS
    WHERE id_huesped = p_id_huesped;

    RETURN v_monto;

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        RETURN 0;
END;
/

-- PROCEDIMIENTO PRINCIPAL


CREATE OR REPLACE PROCEDURE SP_PROCESAR_COBROS_DIARIOS(
    p_fecha DATE,
    p_valor_dolar NUMBER
) IS

    CURSOR c_huespedes IS
        SELECT h.id_huesped,
               h.nom_huesped || ' ' || h.appat_huesped || ' ' || h.apmat_huesped AS full_name,
               r.id_reserva,
               r.cant_personas,
               r.ingreso,
               r.salida,
               hab.valor_habitacion,
               hab.valor_minibar
        FROM HUESPED h
        JOIN RESERVA r ON h.id_huesped = r.id_huesped
        JOIN DETALLE_RESERVA dr ON r.id_reserva = dr.id_reserva
        JOIN HABITACION hab ON dr.id_habitacion = hab.id_habitacion
        WHERE r.salida = p_fecha;

    v_aloj_usd NUMBER;
    v_cons_usd NUMBER;
    v_tour_usd NUMBER;
    v_pers_usd NUMBER;
    v_subtotal_usd NUMBER;
    v_desc_usd NUMBER;
    v_agencia VARCHAR2(100);

BEGIN

    -- Limpieza de tablas
    EXECUTE IMMEDIATE 'TRUNCATE TABLE DETALLE_DIARIO_HUESPEDES';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE REG_ERRORES';

    FOR reg IN c_huespedes LOOP

        -- Cálculo alojamiento
        v_aloj_usd := (reg.valor_habitacion + reg.valor_minibar)
                      * (reg.salida - reg.ingreso);

        -- Recuperación datos auxiliares
        v_cons_usd := fn_monto_consumos(reg.id_huesped);
        v_tour_usd := PKG_COBRANZA.fn_monto_tours(reg.id_huesped);
        v_agencia  := fn_obtener_agencia(reg.id_reserva);

        -- Cargo por personas 
        v_pers_usd := (reg.cant_personas * 35000) / p_valor_dolar;

        -- Subtotal
        v_subtotal_usd := v_aloj_usd + v_cons_usd + v_tour_usd + v_pers_usd;

        -- Descuento agencia
        IF v_agencia = 'Viajes Alberti' THEN
            v_desc_usd := v_subtotal_usd * 0.12;
        ELSE
            v_desc_usd := 0;
        END IF;

        -- Inserción convertida a CLP y redondeada
        INSERT INTO DETALLE_DIARIO_HUESPEDES
        VALUES (
            reg.id_huesped,
            reg.full_name,
            v_agencia,
            ROUND(v_aloj_usd * p_valor_dolar),
            ROUND(v_cons_usd * p_valor_dolar),
            ROUND(v_tour_usd * p_valor_dolar),
            ROUND(v_desc_usd * p_valor_dolar),
            ROUND((v_subtotal_usd - v_desc_usd) * p_valor_dolar)
        );

    END LOOP;

    COMMIT;

EXCEPTION
    WHEN OTHERS THEN
        INSERT INTO REG_ERRORES (id_error, subprograma, mensaje_error)
        VALUES (sq_error.NEXTVAL,
                'SP_PROCESAR_COBROS_DIARIOS',
                SQLERRM);
        ROLLBACK;
END;
/

-- BLOQUE FINAL DE EJECUCIÓN


BEGIN
    SP_PROCESAR_COBROS_DIARIOS(
        TO_DATE('18/08/2021','DD/MM/YYYY'),
        915
    );
END;
/

-- VERIFICACIÓN

SELECT * FROM DETALLE_DIARIO_HUESPEDES;
SELECT * FROM REG_ERRORES;