fn main() {
    let mut x = 1;
    x += {
        x = 10;
        1
    };
    println!("{}", x);
    let mut b = Box::new(1);
    *b += {
        b = Box::new(5);
        1
    };
    println!("{}", *b);
    let mut y: i64 = 7;
    y *= {
        y -= 2;
        3
    };
    println!("{}", y);
}
