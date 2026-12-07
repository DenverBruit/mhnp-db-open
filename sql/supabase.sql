INSERT INTO public.devices (hardware_serial, station_id) 
VALUES ('10000000cd237245', 'meter-02')
ON CONFLICT (hardware_serial) DO UPDATE SET station_id = EXCLUDED.station_id;
