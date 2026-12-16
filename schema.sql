-- ============================================================================
-- MICROSERVICIO 9: ENTREGAS / REPARTIDORES (:8009)
-- Responsabilidad: Asignación de repartidores, ubicación en tiempo real,
--                  control de tiempos, estado de envío y seguridad operativa.
-- Motor: PostgreSQL 14+
-- ============================================================================
-- Arquitectura (Database-per-Service):
-- - Los IDs de otros microservicios (usuario_id, pedido_id, restaurante_id,
--   cliente_id) se guardan como VARCHAR(64) sin FK física para mantener
--   desacoplamiento y compatibilidad con INT o UUID de otros equipos.
-- - Incluye: zonas, turnos, documentos, idempotencia de eventos (Inbox/Outbox),
--   PIN hasheado con límite de intentos, auditoría inmutable y roles de BD.
-- ============================================================================

-- Extensión útil para funciones criptográficas (ej. digest/UUID si se requiere)
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ----------------------------------------------------------------------------
-- FUNCIÓN UTILITARIA: Actualizar automáticamente "actualizado_en"
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_actualizar_timestamp()
RETURNS TRIGGER AS $$
BEGIN
    NEW.actualizado_en = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;


-- ----------------------------------------------------------------------------
-- 1. ZONAS DE COBERTURA
-- Permite validar si el restaurante/cliente están en zona activa y calcular
-- tarifas base o tiempos estimados.
-- ----------------------------------------------------------------------------
CREATE TABLE zonas_cobertura (
    id                      BIGSERIAL PRIMARY KEY,
    nombre                  VARCHAR(100) NOT NULL UNIQUE,
    ciudad                  VARCHAR(100) NOT NULL,
    centro_latitud          NUMERIC(10, 7) NOT NULL CHECK (centro_latitud BETWEEN -90 AND 90),
    centro_longitud         NUMERIC(10, 7) NOT NULL CHECK (centro_longitud BETWEEN -180 AND 180),
    radio_km                NUMERIC(6, 2) NOT NULL CHECK (radio_km > 0),
    tarifa_base             NUMERIC(10, 2) NOT NULL DEFAULT 0.00 CHECK (tarifa_base >= 0),
    activa                  BOOLEAN NOT NULL DEFAULT TRUE,
    creado_en               TIMESTAMPTZ NOT NULL DEFAULT NOW()
);


-- ----------------------------------------------------------------------------
-- 2. REPARTIDORES
-- Perfil operativo vinculado a Auth & Usuarios (:8001) mediante usuario_id.
-- ----------------------------------------------------------------------------
CREATE TABLE repartidores (
    id                      BIGSERIAL PRIMARY KEY,
    usuario_id              VARCHAR(64) NOT NULL UNIQUE, -- ID en Auth (:8001)
    nombre_completo         VARCHAR(150) NOT NULL,
    telefono                VARCHAR(25) NOT NULL,
    documento_identidad     VARCHAR(30) NOT NULL UNIQUE, -- Cédula / DNI / RUC
    foto_url                TEXT,
    zona_principal_id       BIGINT REFERENCES zonas_cobertura(id) ON DELETE SET NULL,

    -- Vehículo
    tipo_vehiculo           VARCHAR(20) NOT NULL
                            CHECK (tipo_vehiculo IN ('bicicleta', 'moto', 'auto', 'pie')),
    placa_vehiculo          VARCHAR(20),
    modelo_vehiculo         VARCHAR(80),

    -- Estado operativo y seguridad
    estado_disponibilidad   VARCHAR(20) NOT NULL DEFAULT 'desconectado'
                            CHECK (estado_disponibilidad IN ('disponible', 'ocupado', 'en_pausa', 'desconectado')),
    activo                  BOOLEAN NOT NULL DEFAULT TRUE,
    verificado              BOOLEAN NOT NULL DEFAULT FALSE,
    bloqueado_por_seguridad BOOLEAN NOT NULL DEFAULT FALSE,
    motivo_bloqueo          TEXT,

    -- Métricas acumuladas
    calificacion_promedio   NUMERIC(3, 2) NOT NULL DEFAULT 5.00
                            CHECK (calificacion_promedio >= 0 AND calificacion_promedio <= 5),
    total_entregas          INTEGER NOT NULL DEFAULT 0 CHECK (total_entregas >= 0),

    creado_en               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actualizado_en          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_repartidores_disponibilidad
    ON repartidores (estado_disponibilidad, zona_principal_id)
    WHERE activo = TRUE AND verificado = TRUE AND bloqueado_por_seguridad = FALSE;

CREATE TRIGGER trg_repartidores_updated
    BEFORE UPDATE ON repartidores
    FOR EACH ROW EXECUTE FUNCTION fn_actualizar_timestamp();


-- ----------------------------------------------------------------------------
-- 3. DOCUMENTOS DE VERIFICACIÓN DEL REPARTIDOR (Seguridad / Cumplimiento)
-- Licencia, seguro/SOAT, matrícula, antecedentes con fecha de vencimiento.
-- ----------------------------------------------------------------------------
CREATE TABLE documentos_repartidor (
    id                      BIGSERIAL PRIMARY KEY,
    repartidor_id           BIGINT NOT NULL REFERENCES repartidores(id) ON DELETE CASCADE,
    tipo_documento          VARCHAR(40) NOT NULL
                            CHECK (tipo_documento IN (
                                'identificacion_oficial',
                                'licencia_conducir',
                                'seguro_vehiculo',
                                'matricula_vehiculo',
                                'antecedentes_penales'
                            )),
    numero_documento        VARCHAR(60),
    archivo_url             TEXT NOT NULL,
    fecha_emision           DATE,
    fecha_vencimiento       DATE,
    estado_validacion       VARCHAR(20) NOT NULL DEFAULT 'pendiente'
                            CHECK (estado_validacion IN ('pendiente', 'aprobado', 'rechazado', 'vencido')),
    revisado_por            VARCHAR(64), -- usuario_id del admin que aprobó
    observaciones           TEXT,
    creado_en               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actualizado_en          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (repartidor_id, tipo_documento)
);

CREATE TRIGGER trg_documentos_updated
    BEFORE UPDATE ON documentos_repartidor
    FOR EACH ROW EXECUTE FUNCTION fn_actualizar_timestamp();


-- ----------------------------------------------------------------------------
-- 4. TURNOS / JORNADAS DEL REPARTIDOR (Control de tiempo conectado)
-- ----------------------------------------------------------------------------
CREATE TABLE turnos_repartidor (
    id                      BIGSERIAL PRIMARY KEY,
    repartidor_id           BIGINT NOT NULL REFERENCES repartidores(id) ON DELETE CASCADE,
    inicio_en               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    fin_en                  TIMESTAMPTZ,
    entregas_completadas    INTEGER NOT NULL DEFAULT 0 CHECK (entregas_completadas >= 0),
    distancia_recorrida_km  NUMERIC(8, 2) NOT NULL DEFAULT 0.00
);

CREATE INDEX idx_turnos_repartidor_activo
    ON turnos_repartidor (repartidor_id)
    WHERE fin_en IS NULL;


-- ----------------------------------------------------------------------------
-- 5. UBICACIÓN (Actual + Historial de Tracking GPS)
-- ----------------------------------------------------------------------------
CREATE TABLE ubicacion_actual_repartidor (
    repartidor_id           BIGINT PRIMARY KEY REFERENCES repartidores(id) ON DELETE CASCADE,
    latitud                 NUMERIC(10, 7) NOT NULL CHECK (latitud BETWEEN -90 AND 90),
    longitud                NUMERIC(10, 7) NOT NULL CHECK (longitud BETWEEN -180 AND 180),
    precision_metros        NUMERIC(6, 2),
    velocidad_kmh           NUMERIC(5, 2) CHECK (velocidad_kmh IS NULL OR velocidad_kmh >= 0),
    rumbo_grados            NUMERIC(5, 2) CHECK (rumbo_grados IS NULL OR (rumbo_grados BETWEEN 0 AND 360)),
    zona_id                 BIGINT REFERENCES zonas_cobertura(id) ON DELETE SET NULL,
    actualizado_en          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_ubicacion_actual_coords
    ON ubicacion_actual_repartidor (latitud, longitud);

CREATE TABLE historial_ubicaciones (
    id                      BIGSERIAL PRIMARY KEY,
    repartidor_id           BIGINT NOT NULL REFERENCES repartidores(id) ON DELETE CASCADE,
    entrega_id              BIGINT, -- Se vincula cuando hay entrega activa
    latitud                 NUMERIC(10, 7) NOT NULL CHECK (latitud BETWEEN -90 AND 90),
    longitud                NUMERIC(10, 7) NOT NULL CHECK (longitud BETWEEN -180 AND 180),
    velocidad_kmh           NUMERIC(5, 2),
    registrado_en           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_historial_ubicaciones_rep_tiempo
    ON historial_ubicaciones (repartidor_id, registrado_en DESC);

CREATE INDEX idx_historial_ubicaciones_entrega
    ON historial_ubicaciones (entrega_id, registrado_en ASC)
    WHERE entrega_id IS NOT NULL;


-- ----------------------------------------------------------------------------
-- 6. ENTREGAS / ENVÍOS
-- Entidad principal del microservicio (:8009).
-- ----------------------------------------------------------------------------
CREATE TABLE entregas (
    id                          BIGSERIAL PRIMARY KEY,
    pedido_id                   VARCHAR(64) NOT NULL UNIQUE, -- ID en Pedidos (:8005)
    restaurante_id              VARCHAR(64) NOT NULL,        -- ID en Restaurantes (:8002)
    cliente_id                  VARCHAR(64) NOT NULL,        -- ID en Auth/Usuarios (:8001)
    repartidor_id               BIGINT REFERENCES repartidores(id) ON DELETE SET NULL,
    zona_id                     BIGINT REFERENCES zonas_cobertura(id) ON DELETE SET NULL,
    correlation_id              VARCHAR(64),                 -- Trazabilidad entre microservicios

    -- Prioridad
    prioridad                   VARCHAR(15) NOT NULL DEFAULT 'normal'
                                CHECK (prioridad IN ('normal', 'express')),

    -- Origen (Restaurante)
    origen_direccion            TEXT NOT NULL,
    origen_latitud              NUMERIC(10, 7) NOT NULL CHECK (origen_latitud BETWEEN -90 AND 90),
    origen_longitud             NUMERIC(10, 7) NOT NULL CHECK (origen_longitud BETWEEN -180 AND 180),
    origen_referencia           TEXT,

    -- Destino (Cliente)
    destino_direccion           TEXT NOT NULL,
    destino_latitud             NUMERIC(10, 7) NOT NULL CHECK (destino_latitud BETWEEN -90 AND 90),
    destino_longitud            NUMERIC(10, 7) NOT NULL CHECK (destino_longitud BETWEEN -180 AND 180),
    destino_referencia          TEXT,
    contacto_cliente_nombre     VARCHAR(120),
    contacto_cliente_telefono   VARCHAR(25),

    -- Estado del envío
    estado                      VARCHAR(30) NOT NULL DEFAULT 'pendiente_asignacion'
                                CHECK (estado IN (
                                    'pendiente_asignacion',
                                    'asignado',
                                    'en_camino_restaurante',
                                    'en_restaurante',
                                    'recogido',
                                    'en_camino_cliente',
                                    'entregado',
                                    'cancelado',
                                    'fallido'
                                )),

    -- Seguridad en entrega (PIN con hash + protección contra fuerza bruta)
    pin_entrega_hash            VARCHAR(128), -- Hash SHA-256/bcrypt del PIN de 4-6 dígitos
    pin_verificado              BOOLEAN NOT NULL DEFAULT FALSE,
    pin_intentos_fallidos       SMALLINT NOT NULL DEFAULT 0 CHECK (pin_intentos_fallidos >= 0),
    pin_bloqueado_hasta         TIMESTAMPTZ,
    foto_prueba_url             TEXT,
    notas_repartidor            TEXT,
    motivo_cancelacion          TEXT,

    -- Distancia y costos de envío
    distancia_estimada_km       NUMERIC(6, 2) CHECK (distancia_estimada_km IS NULL OR distancia_estimada_km >= 0),
    tarifa_envio                NUMERIC(10, 2) NOT NULL DEFAULT 0.00 CHECK (tarifa_envio >= 0),
    propina                     NUMERIC(10, 2) NOT NULL DEFAULT 0.00 CHECK (propina >= 0),

    -- TIEMPOS (Estimados y reales en cada etapa del ciclo)
    tiempo_estimado_min         INTEGER CHECK (tiempo_estimado_min IS NULL OR tiempo_estimado_min > 0),
    tiempo_real_min             INTEGER CHECK (tiempo_real_min IS NULL OR tiempo_real_min >= 0),
    fecha_creacion              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    fecha_asignacion            TIMESTAMPTZ,
    fecha_aceptacion            TIMESTAMPTZ,
    fecha_llegada_restaurante   TIMESTAMPTZ,
    fecha_recogida              TIMESTAMPTZ,
    fecha_llegada_cliente       TIMESTAMPTZ,
    fecha_entrega               TIMESTAMPTZ,
    fecha_cancelacion           TIMESTAMPTZ,

    actualizado_en              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_entregas_estado ON entregas (estado);
CREATE INDEX idx_entregas_repartidor_estado ON entregas (repartidor_id, estado);
CREATE INDEX idx_entregas_fecha_creacion ON entregas (fecha_creacion DESC);
CREATE INDEX idx_entregas_correlation ON entregas (correlation_id) WHERE correlation_id IS NOT NULL;

ALTER TABLE historial_ubicaciones
    ADD CONSTRAINT fk_historial_entrega
    FOREIGN KEY (entrega_id) REFERENCES entregas(id) ON DELETE SET NULL;

CREATE TRIGGER trg_entregas_updated
    BEFORE UPDATE ON entregas
    FOR EACH ROW EXECUTE FUNCTION fn_actualizar_timestamp();


-- ----------------------------------------------------------------------------
-- 7. ASIGNACIONES DE ENTREGA (Ofertas a repartidores)
-- ----------------------------------------------------------------------------
CREATE TABLE asignaciones_entrega (
    id                      BIGSERIAL PRIMARY KEY,
    entrega_id              BIGINT NOT NULL REFERENCES entregas(id) ON DELETE CASCADE,
    repartidor_id           BIGINT NOT NULL REFERENCES repartidores(id) ON DELETE CASCADE,
    estado                  VARCHAR(20) NOT NULL DEFAULT 'pendiente'
                            CHECK (estado IN ('pendiente', 'aceptada', 'rechazada', 'expirada', 'cancelada')),
    distancia_al_origen_km  NUMERIC(6, 2),
    ofrecida_en             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expira_en               TIMESTAMPTZ NOT NULL,
    respondida_en           TIMESTAMPTZ,
    motivo_rechazo          VARCHAR(200)
);

CREATE INDEX idx_asignaciones_entrega ON asignaciones_entrega (entrega_id, estado);
CREATE INDEX idx_asignaciones_repartidor ON asignaciones_entrega (repartidor_id, estado);


-- ----------------------------------------------------------------------------
-- 8. HISTORIAL DE ESTADOS Y TIEMPOS (Auditoría inmutable)
-- ----------------------------------------------------------------------------
CREATE TABLE historial_estados_entrega (
    id                      BIGSERIAL PRIMARY KEY,
    entrega_id              BIGINT NOT NULL REFERENCES entregas(id) ON DELETE CASCADE,
    estado_anterior         VARCHAR(30),
    estado_nuevo            VARCHAR(30) NOT NULL,
    cambiado_por_tipo       VARCHAR(20) NOT NULL
                            CHECK (cambiado_por_tipo IN ('sistema', 'repartidor', 'restaurante', 'cliente', 'admin')),
    cambiado_por_id         VARCHAR(64),
    latitud                 NUMERIC(10, 7),
    longitud                NUMERIC(10, 7),
    observacion             TEXT,
    registrado_en           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_historial_estados_entrega
    ON historial_estados_entrega (entrega_id, registrado_en ASC);


-- ----------------------------------------------------------------------------
-- 9. INCIDENCIAS EN RUTA
-- ----------------------------------------------------------------------------
CREATE TABLE incidencias_entrega (
    id                      BIGSERIAL PRIMARY KEY,
    entrega_id              BIGINT NOT NULL REFERENCES entregas(id) ON DELETE CASCADE,
    repartidor_id           BIGINT REFERENCES repartidores(id) ON DELETE SET NULL,
    tipo                    VARCHAR(40) NOT NULL
                            CHECK (tipo IN (
                                'cliente_ausente',
                                'direccion_incorrecta',
                                'demora_restaurante',
                                'pedido_danado',
                                'problema_vehiculo',
                                'emergencia_seguridad',
                                'otro'
                            )),
    descripcion             TEXT NOT NULL,
    evidencia_url           TEXT,
    estado_resolucion       VARCHAR(20) NOT NULL DEFAULT 'abierta'
                            CHECK (estado_resolucion IN ('abierta', 'en_revision', 'resuelta')),
    creado_en               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    resuelto_en             TIMESTAMPTZ
);


-- ----------------------------------------------------------------------------
-- 10. AUDITORÍA DE SEGURIDAD (Inmutable / Append-Only)
-- Registra acciones críticas: intentos fallidos de PIN, bloqueos, cambios
-- administrativos o accesos sospechosos con IP y usuario del JWT.
-- ----------------------------------------------------------------------------
CREATE TABLE auditoria_seguridad (
    id                      BIGSERIAL PRIMARY KEY,
    actor_usuario_id        VARCHAR(64), -- Desde el token JWT del API Gateway
    actor_rol               VARCHAR(30), -- 'repartidor', 'admin', 'sistema', etc.
    accion                  VARCHAR(80) NOT NULL, -- Ej: 'PIN_FALLIDO', 'REPARTIDOR_BLOQUEADO', 'REASIGNACION_MANUAL'
    recurso_tipo            VARCHAR(40) NOT NULL, -- 'entrega', 'repartidor', 'documento'
    recurso_id              VARCHAR(64) NOT NULL,
    ip_origen               INET,
    detalles                JSONB,
    registrado_en           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_auditoria_seguridad_accion
    ON auditoria_seguridad (accion, registrado_en DESC);


-- ----------------------------------------------------------------------------
-- 11. INTEGRACIÓN CON BROKER "Br" (Inbox + Outbox para otros microservicios)
-- - eventos_inbox: evita procesar 2 veces el mismo evento de Pedidos (:8005)
--   o Pagos (:8007) usando idempotency_key / event_id.
-- - eventos_outbox: garantiza publicar eventos hacia Pedidos (:8005) y
--   Notificaciones (:8010) sin pérdida de mensajes.
-- ----------------------------------------------------------------------------
CREATE TABLE eventos_inbox (
    id                      BIGSERIAL PRIMARY KEY,
    event_id                VARCHAR(100) NOT NULL UNIQUE, -- Idempotency-Key del evento recibido
    servicio_origen         VARCHAR(50) NOT NULL,         -- Ej: 'pedidos-8005', 'pagos-8007'
    tipo_evento             VARCHAR(80) NOT NULL,         -- Ej: 'pedido.pagado', 'pedido.cancelado'
    payload                 JSONB NOT NULL,
    estado_proceso          VARCHAR(20) NOT NULL DEFAULT 'procesado'
                            CHECK (estado_proceso IN ('procesado', 'ignorado', 'error')),
    recibido_en             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE eventos_outbox (
    id                      BIGSERIAL PRIMARY KEY,
    agregado_tipo           VARCHAR(40) NOT NULL DEFAULT 'entrega',
    agregado_id             BIGINT NOT NULL,
    tipo_evento             VARCHAR(80) NOT NULL, -- Ej: 'entrega.asignada', 'entrega.en_camino', 'entrega.entregada'
    correlation_id          VARCHAR(64),
    payload                 JSONB NOT NULL,
    estado_publicacion      VARCHAR(20) NOT NULL DEFAULT 'pendiente'
                            CHECK (estado_publicacion IN ('pendiente', 'publicado', 'fallido')),
    intentos                INTEGER NOT NULL DEFAULT 0,
    creado_en               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    publicado_en            TIMESTAMPTZ
);

CREATE INDEX idx_outbox_pendientes
    ON eventos_outbox (estado_publicacion, creado_en ASC)
    WHERE estado_publicacion = 'pendiente';


-- ============================================================================
-- SEGURIDAD A NIVEL DE BASE DE DATOS (INMUTABILIDAD Y TRANSICIONES)
-- ============================================================================

-- 1. Impedir UPDATE o DELETE en tablas de auditoría e historial
CREATE OR REPLACE FUNCTION fn_bloquear_modificacion_auditoria()
RETURNS TRIGGER AS $$
BEGIN
    RAISE EXCEPTION 'Operación % no permitida en tabla de auditoría inmutable (%)', TG_OP, TG_TABLE_NAME;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_inmutable_auditoria_seguridad
    BEFORE UPDATE OR DELETE ON auditoria_seguridad
    FOR EACH ROW EXECUTE FUNCTION fn_bloquear_modificacion_auditoria();

CREATE TRIGGER trg_inmutable_historial_estados
    BEFORE UPDATE OR DELETE ON historial_estados_entrega
    FOR EACH ROW EXECUTE FUNCTION fn_bloquear_modificacion_auditoria();

-- 2. Validar que una entrega finalizada ('entregado', 'cancelado') no retroceda
CREATE OR REPLACE FUNCTION fn_validar_transicion_entrega()
RETURNS TRIGGER AS $$
BEGIN
    IF OLD.estado IN ('entregado', 'cancelado') AND NEW.estado <> OLD.estado THEN
        RAISE EXCEPTION 'No se puede cambiar el estado de una entrega ya % (id=%)', OLD.estado, OLD.id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_validar_transicion_entrega
    BEFORE UPDATE OF estado ON entregas
    FOR EACH ROW EXECUTE FUNCTION fn_validar_transicion_entrega();


-- ============================================================================
-- VISTAS ÚTILES Y VISTAS SEGURAS (SIN EXPONER DATOS SENSIBLES)
-- ============================================================================

-- Vista pública/segura de repartidores (oculta documento_identidad y teléfono)
CREATE OR REPLACE VIEW v_repartidores_disponibles AS
SELECT
    r.id AS repartidor_id,
    r.usuario_id,
    r.nombre_completo,
    r.tipo_vehiculo,
    r.calificacion_promedio,
    u.latitud,
    u.longitud,
    u.zona_id,
    u.actualizado_en AS ultima_ubicacion_en
FROM repartidores r
JOIN ubicacion_actual_repartidor u ON u.repartidor_id = r.id
WHERE r.activo = TRUE
  AND r.verificado = TRUE
  AND r.bloqueado_por_seguridad = FALSE
  AND r.estado_disponibilidad = 'disponible';

-- Vista de métricas de tiempo por entrega (en minutos)
CREATE OR REPLACE VIEW v_metricas_tiempo_entregas AS
SELECT
    e.id AS entrega_id,
    e.pedido_id,
    e.repartidor_id,
    e.prioridad,
    e.estado,
    e.tiempo_estimado_min,
    ROUND(EXTRACT(EPOCH FROM (e.fecha_aceptacion - e.fecha_creacion)) / 60.0, 2) AS min_hasta_aceptacion,
    ROUND(EXTRACT(EPOCH FROM (e.fecha_recogida - e.fecha_aceptacion)) / 60.0, 2) AS min_recogida_restaurante,
    ROUND(EXTRACT(EPOCH FROM (e.fecha_entrega - e.fecha_recogida)) / 60.0, 2) AS min_trayecto_cliente,
    ROUND(EXTRACT(EPOCH FROM (e.fecha_entrega - e.fecha_creacion)) / 60.0, 2) AS min_total_real
FROM entregas e;


-- ============================================================================
-- ROLES Y PERMISOS DE BASE DE DATOS (Mínimo privilegio)
-- Nota: Cambia las contraseñas antes de usar en producción.
-- ============================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_entregas_app') THEN
        CREATE ROLE svc_entregas_app LOGIN PASSWORD 'CAMBIAR_PASSWORD_APP_SEGURO';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'svc_entregas_readonly') THEN
        CREATE ROLE svc_entregas_readonly LOGIN PASSWORD 'CAMBIAR_PASSWORD_READONLY';
    END IF;
END
$$;

GRANT USAGE ON SCHEMA public TO svc_entregas_app, svc_entregas_readonly;

-- App: lectura/escritura controlada (sin TRUNCATE ni DROP)
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO svc_entregas_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO svc_entregas_app;

-- Solo lectura para reportes/monitoreo
GRANT SELECT ON ALL TABLES IN SCHEMA public TO svc_entregas_readonly;
