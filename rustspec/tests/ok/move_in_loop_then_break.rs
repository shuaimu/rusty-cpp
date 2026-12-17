struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) {
    println!("{}", 0);
}

fn main() {
    let d = D { id: 1 };
    let mut i = 0;
    loop {
        i += 1;
        if i == 3 {
            eat(d);
            break;
        }
        println!("{}", i);
    }
    println!("{}", 100);
}
