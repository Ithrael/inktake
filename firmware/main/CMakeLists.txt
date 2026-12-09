idf_component_register(SRCS "recorder.c" "board.c" "wav.c" "storage.c" "display.c" "mobile.c" "wifi_transfer.c"
    INCLUDE_DIRS "." PRIV_REQUIRES esp_driver_gpio esp_driver_i2s esp_driver_i2c
    esp_driver_sdmmc esp_driver_spi esp_adc fatfs sdmmc esp_timer esp_hw_support esp_psram esp_pm
    bt nvs_flash esp_driver_usb_serial_jtag esp_wifi esp_netif esp_event esp_http_server)
