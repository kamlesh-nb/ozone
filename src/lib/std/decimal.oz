extern("ozone") fn roundDecimal(value: decimal, places: int): decimal;

extern("ozone") fn stop(message: string): void;

pub fn round(self: decimal, places: int): decimal {
    if (places < 0 || places > 36) {
        stop(`a decimal has from 0 to 36 places, and not ${places}`);
    }
    return roundDecimal(self, places);
}
